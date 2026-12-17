import Foundation

public struct FinderArchiveRequest: Sendable {
    public enum Action: String, Sendable { case here = "extract-here", chooseDestination = "extract-to" }
    public let source: URL
    public let action: Action
    /// Finder receives a fresh per-process capability over the local notification channel.
    /// Ordinary external deep links may open review UI, but cannot start file writes.
    public static func decode(_ url: URL, token: String) -> Self? {
        guard !token.isEmpty, url.scheme == "desktophub", url.host == "files", url.user == nil, url.password == nil,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false), let q = c.queryItems else { return nil }
        func unique(_ name: String) -> String? { let values = q.filter { $0.name == name }; return values.count == 1 ? values[0].value : nil }
        guard unique("token") == token, let raw = unique("action"), let action = Action(rawValue: raw),
              let path = unique("path"), path.hasPrefix("/"), !path.contains("\0") else { return nil }
        return Self(source: URL(fileURLWithPath: path), action: action)
    }
}
