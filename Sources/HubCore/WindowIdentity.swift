import Foundation
import CoreGraphics

public struct WindowIdentityObservation: Sendable {
    public let id: UInt32
    public let pid: Int32
    public let title: String?
    public let frame: CGRect
    public init(id: UInt32, pid: Int32, title: String?, frame: CGRect) { self.id = id; self.pid = pid; self.title = title; self.frame = frame }
}

public enum WindowIdentityMatcher {
    // Chromium's accessibility title can include a memory warning which the
    // capture title omits. Remove only that known decoration, never fuzzy-match
    // unrelated titles or choose the nearest window.
    private static let memoryWarning = try! NSRegularExpression(pattern: " - (?:内存使用量高|High memory usage) - [0-9.,]+\\s*(?:KB|MB|GB|TB)(?= - |$)", options: .caseInsensitive)
    private static func comparable(_ title: String) -> String {
        memoryWarning.stringByReplacingMatches(in: title, range: NSRange(title.startIndex..., in: title), withTemplate: "")
    }
    /// An unresolved or ambiguous match must fall back to an icon, never another window's pixels.
    public static func match(pid: Int32, title: String, frame: CGRect, observations: [WindowIdentityObservation]) -> UInt32? {
        let title = comparable(title)
        let matches = observations.filter { value in
            guard value.pid == pid else { return false }
            if let other = value.title, !other.isEmpty, !title.isEmpty, comparable(other) != title { return false }
            return abs(value.frame.minX - frame.minX) <= 2 && abs(value.frame.minY - frame.minY) <= 2 && abs(value.frame.width - frame.width) <= 2 && abs(value.frame.height - frame.height) <= 2
        }
        if matches.count == 1 { return matches[0].id }
        guard matches.isEmpty, !title.isEmpty else { return nil }
        // Exact unique titles can identify a window whose AX frame is stale (minimized/moved).
        let titled = observations.filter { $0.pid == pid && $0.title.map(comparable) == title }
        return titled.count == 1 ? titled[0].id : nil
    }
}
