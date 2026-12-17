import Foundation

/// A file type offered by "New file". The catalogue is built in; the user
/// chooses which entries appear in the Finder submenu and in which order, so the
/// extension process only needs the selected subset, not the whole table.
public struct FileTemplate: Codable, Equatable, Identifiable, Sendable {
    /// The extension, which doubles as the stable identity.
    public let id: String
    public let titleZh: String
    public let titleEn: String
    /// SF Symbol shown next to the menu item and in settings.
    public let symbol: String
    /// Starter body. `{{name}}` is replaced with the file name without extension.
    public let content: String
    public init(id: String, titleZh: String, titleEn: String, symbol: String, content: String) {
        self.id = id; self.titleZh = titleZh; self.titleEn = titleEn; self.symbol = symbol; self.content = content
    }
    public func title(english: Bool) -> String { english ? titleEn : titleZh }
    public var menuTitle: String { titleZh + " (." + id + ")" }
    /// The body written to disk for a file called `stem`.
    public func body(stem: String) -> String { content.replacingOccurrences(of: "{{name}}", with: stem) }
}

public enum FileTemplateCatalog {
    public static let all: [FileTemplate] = [
        .init(id: "txt", titleZh: "文本文档", titleEn: "Text document", symbol: "doc.text", content: ""),
        .init(id: "md", titleZh: "Markdown", titleEn: "Markdown", symbol: "doc.richtext", content: "# {{name}}\n"),
        .init(id: "json", titleZh: "JSON", titleEn: "JSON", symbol: "curlybraces", content: "{\n}\n"),
        .init(id: "html", titleZh: "网页", titleEn: "Web page", symbol: "chevron.left.forwardslash.chevron.right",
              content: "<!doctype html>\n<html lang=\"zh-CN\">\n<head>\n<meta charset=\"utf-8\">\n<title>{{name}}</title>\n</head>\n<body>\n</body>\n</html>\n"),
        .init(id: "css", titleZh: "样式表", titleEn: "Stylesheet", symbol: "paintbrush", content: "/* {{name}} */\n"),
        .init(id: "js", titleZh: "JavaScript", titleEn: "JavaScript", symbol: "chevron.left.forwardslash.chevron.right", content: ""),
        .init(id: "ts", titleZh: "TypeScript", titleEn: "TypeScript", symbol: "chevron.left.forwardslash.chevron.right", content: ""),
        .init(id: "py", titleZh: "Python", titleEn: "Python", symbol: "chevron.left.forwardslash.chevron.right", content: "#!/usr/bin/env python3\n\n"),
        .init(id: "sh", titleZh: "Shell 脚本", titleEn: "Shell script", symbol: "terminal", content: "#!/bin/zsh\nset -euo pipefail\n\n"),
        .init(id: "csv", titleZh: "表格", titleEn: "Spreadsheet", symbol: "tablecells", content: ""),
        .init(id: "yml", titleZh: "YAML", titleEn: "YAML", symbol: "list.bullet.rectangle", content: ""),
        .init(id: "xml", titleZh: "XML", titleEn: "XML", symbol: "chevron.left.forwardslash.chevron.right", content: "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
    ]
    /// Shipped selection. Everything else stays off until the user asks for it.
    public static let defaults = ["txt", "md", "json", "html"]

    public static func template(_ id: String) -> FileTemplate? { all.first { $0.id == id } }

    /// Catalogue order, deduplicated, with ids the catalogue no longer knows
    /// dropped — so the stored selection is always something we can render.
    public static func order(_ ids: [String]) -> [String] {
        let index = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1.id, $0) })
        return Array(Set(ids)).filter { index[$0] != nil }.sorted { index[$0]! < index[$1]! }
    }

    /// Enabled entries in catalogue order; unknown ids are dropped.
    public static func resolve(_ ids: [String]) -> [FileTemplate] { order(ids).compactMap(template) }

    /// What the Finder extension shows when it has not heard from the host yet.
    public static var fallback: [FileTemplate] { resolve(defaults) }
}
