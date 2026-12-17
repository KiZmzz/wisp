import Foundation

public struct SystemDockTile: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case app, folder, spacer(DockSpacer) }
    public var kind: Kind
    public var url: URL?
    public var label: String
}

public struct SystemDockLayout: Sendable {
    public let tiles: [SystemDockTile]
    public let skipped: Int
    public enum ReadError: Error { case missingSections, invalidSection }

    /// Decode persistent tiles only. Recent/running apps are transient and are
    /// supplied separately by the app bar's workspace model.
    public static func decode(_ root: [String: Any]) throws -> Self {
        guard root["persistent-apps"] != nil || root["persistent-others"] != nil else { throw ReadError.missingSections }
        var tiles: [SystemDockTile] = [], skipped = 0, seen = Set<String>()
        for section in ["persistent-apps", "persistent-others"] {
            guard let raw = root[section] else { continue }
            guard let list = raw as? [Any] else { throw ReadError.invalidSection }
            for value in list {
                guard let tile = value as? [String: Any], let type = tile["tile-type"] as? String else { skipped += 1; continue }
                if type == "spacer-tile" || type == "small-spacer-tile" || type == "flex-spacer-tile" {
                    tiles.append(SystemDockTile(kind: .spacer(type == "small-spacer-tile" ? .small : .flex), label: "")); continue
                }
                guard ["file-tile", "directory-tile"].contains(type),
                      let data = tile["tile-data"] as? [String: Any],
                      let file = data["file-data"] as? [String: Any],
                      let rawURL = file["_CFURLString"] as? String, let url = fileURL(rawURL) else { skipped += 1; continue }
                let app = type == "file-tile" && url.pathExtension.lowercased() == "app"
                guard app || type == "directory-tile" else { skipped += 1; continue }
                guard seen.insert(url.path).inserted else { continue }
                tiles.append(SystemDockTile(kind: app ? .app : .folder, url: url, label: data["file-label"] as? String ?? url.deletingPathExtension().lastPathComponent))
            }
        }
        return Self(tiles: tiles, skipped: skipped)
    }
    private static func fileURL(_ text: String) -> URL? {
        if text.hasPrefix("/") { return URL(fileURLWithPath: text).standardizedFileURL }
        guard let url = URL(string: text), url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost", url.path.hasPrefix("/") else { return nil }
        return url.standardizedFileURL
    }
}
