import Foundation

public enum LauncherPinchAction: Sendable { case open, close }
public struct LauncherTouchPoint: Sendable {
    public let id: Int
    public let position: CGPoint
    public init(id: Int, position: CGPoint) { self.id = id; self.position = position }
}

/// Geometry only: one decision per touch sequence. These thresholds are ours,
/// not claimed to be LaunchOS's recovered constants.
public struct LauncherPinchRecognizer: Sendable {
    private var identities = Set<Int>()
    private var center = CGPoint.zero
    private var radius = 0.0
    private var rejected = false
    private var fired = false
    public var isArmed: Bool { !identities.isEmpty && !rejected }
    public init() {}
    public mutating func reset() { identities = []; radius = 0; rejected = false; fired = false }
    public mutating func update(_ points: [LauncherTouchPoint], mode: String) -> LauncherPinchAction? {
        guard !points.isEmpty else { reset(); return nil }
        guard !rejected, !fired else { return nil }
        let accepted = mode == "three" ? points.count == 3 : mode == "five" ? points.count == 5 : mode == "fourOrFive" && (points.count == 4 || points.count == 5)
        guard accepted else {
            if !identities.isEmpty { rejected = true }; return nil
        }
        guard points.allSatisfy({ $0.position.x.isFinite && $0.position.y.isFinite }) else { rejected = true; return nil }
        let ids = Set(points.map(\.id))
        guard ids.count == points.count else { rejected = true; return nil }
        let centroid = CGPoint(x: points.reduce(0) { $0 + $1.position.x } / Double(points.count), y: points.reduce(0) { $0 + $1.position.y } / Double(points.count))
        let spread = sqrt(points.reduce(0) { $0 + pow($1.position.x - centroid.x, 2) + pow($1.position.y - centroid.y, 2) } / Double(points.count))
        if identities.isEmpty || (mode == "fourOrFive" && ids.isSuperset(of: identities) && ids.count > identities.count) {
            identities = ids; center = centroid; radius = spread; return nil
        }
        guard identities == ids, radius > 0.025 else { rejected = true; return nil }
        guard hypot(centroid.x - center.x, centroid.y - center.y) <= 0.12 else { rejected = true; return nil }
        let ratio = spread / radius
        if ratio <= 0.78 { fired = true; return .open }
        if ratio >= 1.25 { fired = true; return .close }
        return nil
    }
}
