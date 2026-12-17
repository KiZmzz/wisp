import Foundation

public enum DockInteractionGeometry {
    /// The icon band, excluding the plate padding and indicator strip. There is
    /// no invisible activation margin above or outside the bar.
    public static func iconBand(bar: CGRect, iconSize: Double, vertical: Bool, reflections: Bool = false) -> CGRect {
        if vertical { return CGRect(x: bar.midX - iconSize / 2, y: bar.minY, width: iconSize, height: bar.height) }
        let reflection = reflections ? iconSize * DockReflection.heightRatio : 0
        return CGRect(x: bar.minX, y: bar.midY + reflection / 2 - iconSize / 2, width: bar.width, height: iconSize)
    }
    public static func dropTarget(point: CGPoint, bar: CGRect, vertical: Bool, candidates: [(id: String, center: Double)]) -> (id: String, after: Bool)? {
        guard bar.contains(point), !candidates.isEmpty else { return nil }
        let axis = vertical ? bar.maxY - point.y : point.x - bar.minX
        guard let closest = candidates.min(by: { abs($0.center - axis) < abs($1.center - axis) }) else { return nil }
        return (closest.id, axis >= closest.center)
    }
    /// Leave the source slot as a placeholder and move only intervening tiles.
    /// The actual persisted order changes once, at drop, so cancelling is free.
    public static func dragShifts(widths: [Double], source: Int, insertion: Int, spacing: Double) -> [Double] {
        guard widths.indices.contains(source) else { return Array(repeating: 0, count: widths.count) }
        let boundary = max(0, min(widths.count, insertion))
        let destination = boundary > source ? boundary - 1 : boundary
        let pitch = widths[source] + spacing
        return widths.indices.map { index in
            if destination > source, index > source, index <= destination { return -pitch }
            if destination < source, index >= destination, index < source { return pitch }
            return 0
        }
    }

    /// Drag offsets for a bar that also contains fixed tiles.
    ///
    /// Only movable items take part in the index space, so a fixed tile (Launchpad, Trash,
    /// Settings) never slides and never counts towards the insertion point. Returns
    /// `slotIndex → offset` for the tiles that actually move; anything missing stays put.
    public static func movableDragShifts(movable: [Bool], widths: [Double], source: Int,
                                         targetIndex: Int, after: Bool, spacing: Double) -> [Int: Double] {
        guard movable.count == widths.count, movable.indices.contains(source), movable[source] else { return [:] }
        let indices = movable.indices.filter { movable[$0] }
        guard let sourceMovable = indices.firstIndex(of: source) else { return [:] }
        let boundary = targetIndex + (after ? 1 : 0)
        let insertion = indices.filter { $0 < boundary }.count
        let offsets = dragShifts(widths: indices.map { widths[$0] }, source: sourceMovable,
                                 insertion: insertion, spacing: spacing)
        var result: [Int: Double] = [:]
        for (index, slot) in indices.enumerated() where offsets[index] != 0 { result[slot] = offsets[index] }
        return result
    }
}
