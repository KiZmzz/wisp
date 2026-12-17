import Foundation

/// Gesture state is independent of SwiftUI rendering. Positive motion reveals the previous page.
public struct LauncherPageMotion: Sendable {
    public private(set) var offset = 0.0
    private var velocity = 0.0
    public init() {}
    public mutating func move(by delta: Double, elapsed: Double, width: Double, page: Int, count: Int) {
        guard width > 0, delta.isFinite, elapsed.isFinite else { return }
        let blocked = (page == 0 && offset + delta > 0) || (page >= count - 1 && offset + delta < 0)
        offset = max(-width, min(width, offset + delta * (blocked ? 0.22 : 1)))
        velocity = delta / max(0.008, elapsed)
    }
    public func destination(page: Int, count: Int, width: Double, threshold: Double = 50) -> Int {
        guard width > 0, count > 0 else { return 0 }
        let projected = offset + max(-width * 0.35, min(width * 0.35, velocity * 0.12))
        let direction = abs(projected) > min(max(1, threshold), width * 0.12) ? (projected < 0 ? 1 : -1) : 0
        return max(0, min(count - 1, page + direction))
    }
}
