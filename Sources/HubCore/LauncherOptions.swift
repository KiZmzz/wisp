import Foundation

public enum LauncherSort: String, Codable, CaseIterable, Sendable {
    case custom, name, added, lastUsed, category
    public func title(english: Bool) -> String {
        switch self {
        case .custom: return english ? "Custom" : "自定义"
        case .name: return english ? "Name" : "名称"
        case .added: return english ? "Date added" : "添加日期"
        case .lastUsed: return english ? "Last opened" : "上次使用"
        case .category: return english ? "Category" : "类型"
        }
    }
}
public enum LauncherPlacement: String, Codable, CaseIterable, Sendable {
    case mixed, first, last
    public func title(english: Bool) -> String {
        switch self {
        case .mixed: return english ? "Mixed" : "混排"
        case .first: return english ? "Before apps" : "应用之前"
        case .last: return english ? "After apps" : "应用之后"
        }
    }
}

public struct LauncherOptions: Codable, Equatable, Sendable {
    public var columns = 7
    public var rows = 5
    public var iconSize = 124.0
    public var hideNames = false
    public var windowed = false
    public var scrolling = false
    public var sort: LauncherSort = .custom
    public var descending = false
    public var folders: LauncherPlacement = .mixed
    public var appleApps: LauncherPlacement = .mixed
    public var sortFolderContents = false
    public var searchHidden = false
    /// 0 resumes; -1 always returns home; positive values are elapsed seconds.
    public var returnHomeAfter = 0.0
    /// cursor, active, main. Dock's display is resolved separately by the host.
    public var screen = "cursor"
    /// blur, wallpaper, glass.
    public var background = "blur"
    public var hotCorner = "off"
    /// off, three, fourOrFive, five.
    public var pinch = "off"
    public var sourceFolders: [String] = []
    public init() {}
    public var pageSize: Int { min(12, max(4, columns)) * min(8, max(3, rows)) }
    public var folderPageSize: Int { min(12, max(4, columns)) * min(3, max(1, rows)) }
    private enum CodingKeys: String, CodingKey {
        case columns, rows, iconSize, hideNames, windowed, scrolling, sort, descending, folders, appleApps, sortFolderContents, searchHidden, returnHomeAfter, screen, background, hotCorner, pinch, sourceFolders
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        columns = min(12, max(4, try c.decodeIfPresent(Int.self, forKey: .columns) ?? columns))
        rows = min(8, max(3, try c.decodeIfPresent(Int.self, forKey: .rows) ?? rows))
        iconSize = min(128, max(40, try c.decodeIfPresent(Double.self, forKey: .iconSize) ?? iconSize))
        hideNames = try c.decodeIfPresent(Bool.self, forKey: .hideNames) ?? hideNames
        windowed = try c.decodeIfPresent(Bool.self, forKey: .windowed) ?? windowed
        scrolling = try c.decodeIfPresent(Bool.self, forKey: .scrolling) ?? scrolling
        sort = try c.decodeIfPresent(LauncherSort.self, forKey: .sort) ?? sort
        descending = try c.decodeIfPresent(Bool.self, forKey: .descending) ?? descending
        folders = try c.decodeIfPresent(LauncherPlacement.self, forKey: .folders) ?? folders
        appleApps = try c.decodeIfPresent(LauncherPlacement.self, forKey: .appleApps) ?? appleApps
        sortFolderContents = try c.decodeIfPresent(Bool.self, forKey: .sortFolderContents) ?? sortFolderContents
        searchHidden = try c.decodeIfPresent(Bool.self, forKey: .searchHidden) ?? searchHidden
        returnHomeAfter = try c.decodeIfPresent(Double.self, forKey: .returnHomeAfter) ?? returnHomeAfter
        screen = try c.decodeIfPresent(String.self, forKey: .screen) ?? screen
        background = try c.decodeIfPresent(String.self, forKey: .background) ?? background
        hotCorner = try c.decodeIfPresent(String.self, forKey: .hotCorner) ?? hotCorner
        pinch = try c.decodeIfPresent(String.self, forKey: .pinch) ?? pinch
        sourceFolders = try c.decodeIfPresent([String].self, forKey: .sourceFolders) ?? []
    }
}

public struct LauncherAppDetails: Sendable {
    public var name: String
    public var added: Date?
    public var lastUsed: Date?
    public var category: String
    public init(name: String, added: Date? = nil, lastUsed: Date? = nil, category: String = "") {
        self.name = name; self.added = added; self.lastUsed = lastUsed; self.category = category
    }
}

public enum LauncherLayout {
    /// Presentation sorting never overwrites the user's custom arrangement.
    public static func sorted(_ items: [LauncherItem], options: LauncherOptions, apps: [String: LauncherAppDetails], arrangeCustom: Bool = false) -> [LauncherItem] {
        guard options.sort != .custom || arrangeCustom else { return items }
        func name(_ item: LauncherItem) -> String { item.title ?? item.appID.flatMap { apps[$0]?.name } ?? "" }
        func rank(_ value: Bool, placement: LauncherPlacement) -> Int { placement == .mixed ? 0 : (placement == .first ? (value ? 0 : 1) : (value ? 1 : 0)) }
        let input = items.filter { !$0.isEmptySlot }.map { item -> LauncherItem in
            var item = item
            if options.sortFolderContents, let children = item.children {
                var nested = options; nested.sortFolderContents = false; nested.folders = .mixed
                item.children = sorted(children, options: nested, apps: apps, arrangeCustom: arrangeCustom)
            }
            return item
        }
        return input.enumerated().sorted { a, b in
            let x = a.element, y = b.element
            let folderX = rank(x.isFolder, placement: options.folders), folderY = rank(y.isFolder, placement: options.folders)
            if folderX != folderY { return folderX < folderY }
            let appleX = x.appID?.hasPrefix("com.apple.") == true, appleY = y.appID?.hasPrefix("com.apple.") == true
            let appX = rank(appleX, placement: options.appleApps), appY = rank(appleY, placement: options.appleApps)
            if appX != appY { return appX < appY }
            let ax = x.appID.flatMap { apps[$0] }, ay = y.appID.flatMap { apps[$0] }
            var comparison: ComparisonResult = .orderedSame
            switch options.sort {
            case .added: comparison = (ax?.added ?? .distantPast).compare(ay?.added ?? .distantPast)
            case .lastUsed: comparison = (ax?.lastUsed ?? .distantPast).compare(ay?.lastUsed ?? .distantPast)
            case .category: comparison = (ax?.category ?? "").localizedStandardCompare(ay?.category ?? "")
            default: break
            }
            if comparison == .orderedSame, options.sort != .custom { comparison = name(x).localizedStandardCompare(name(y)) }
            if comparison == .orderedSame { return a.offset < b.offset }
            return options.descending ? comparison == .orderedDescending : comparison == .orderedAscending
        }.map(\.element)
    }

    public static func reorganize(_ items: [LauncherItem], pageSize: Int, pages: Set<Int>, acrossPages: Bool, ungroup: Bool, options: LauncherOptions, apps: [String: LauncherAppDetails]) -> [LauncherItem] {
        let size = max(1, pageSize)
        let chunks = stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min(items.count, $0 + size)]) }
        let selected = pages.filter { chunks.indices.contains($0) }
        guard let last = selected.max() else { return items }
        func process(_ values: [LauncherItem]) -> [LauncherItem] {
            let values = ungroup ? values.flatMap { $0.children ?? [$0] } : values
            return sorted(values.filter { !$0.isEmptySlot }, options: options, apps: apps, arrangeCustom: true)
        }
        func padded(_ values: [LauncherItem]) -> [LauncherItem] {
            var result = values
            if result.isEmpty { result.append(.emptySlot()) }
            while result.count % size != 0 { result.append(.emptySlot()) }; return result
        }
        var pool = acrossPages ? process(selected.sorted().flatMap { chunks[$0] }) : []
        var result: [LauncherItem] = []
        for index in chunks.indices {
            if !selected.contains(index) { result += padded(chunks[index]); continue }
            if acrossPages {
                let count = index == last ? pool.count : min(size, pool.count)
                result += padded(Array(pool.prefix(count))); pool.removeFirst(count)
            } else { result += padded(process(chunks[index])) }
        }
        while result.last?.isEmptySlot == true { result.removeLast() }; return result
    }

    public static func ungroup(_ ids: Set<String>, items: [LauncherItem]) -> [LauncherItem] {
        items.flatMap { ids.contains($0.id) ? ($0.children ?? [$0]) : [$0] }
    }

    /// Extract a batch atomically in visual order; selected parents own their children.
    private static func extract(_ ids: Set<String>, from items: [LauncherItem]) -> (remaining: [LauncherItem], moved: [LauncherItem]) {
        var remaining: [LauncherItem] = [], moved: [LauncherItem] = []
        for var item in items {
            if ids.contains(item.id) { moved.append(item); continue }
            if let children = item.children {
                moved += children.filter { ids.contains($0.id) }
                item.children = children.filter { !ids.contains($0.id) }
                if !children.isEmpty, item.children?.isEmpty == true { continue }
            }
            remaining.append(item)
        }
        return (remaining, moved)
    }
    public static func move(_ ids: Set<String>, before target: String?, after: Bool = false, endIndex: Int = .max, items: [LauncherItem]) -> [LauncherItem] {
        guard !ids.isEmpty, target.map({ !ids.contains($0) }) ?? true else { return items }
        var (result, moved) = extract(ids, from: items)
        guard !moved.isEmpty else { return items }
        if let target {
            if let i = result.firstIndex(where: { $0.id == target }) { result.insert(contentsOf: moved, at: i + (after ? 1 : 0)) }
            else {
                guard !moved.contains(where: \.isFolder) else { return items }
                guard let i = result.firstIndex(where: { $0.children?.contains(where: { $0.id == target }) == true }),
                      let j = result[i].children?.firstIndex(where: { $0.id == target }) else { return items }
                result[i].children?.insert(contentsOf: moved, at: j + (after ? 1 : 0))
            }
        } else { result.insert(contentsOf: moved, at: max(0, min(endIndex, result.count))) }
        return result
    }
    public static func group(_ ids: Set<String>, into target: String?, name: String, items: [LauncherItem]) -> [LauncherItem] {
        guard !ids.isEmpty, target.map({ !ids.contains($0) }) ?? true else { return items }
        var (result, moved) = extract(ids, from: items)
        let apps = moved.flatMap { $0.children ?? [$0] }.filter { !$0.isEmptySlot }
        guard !apps.isEmpty else { return items }
        if let target {
            guard let i = result.firstIndex(where: { $0.id == target }) else { return items }
            if result[i].isFolder { result[i].children?.append(contentsOf: apps) }
            else { result[i] = LauncherItem(folder: name, children: [result[i]] + apps) }
        } else {
            let original = items.firstIndex { ids.contains($0.id) } ?? result.count
            result.insert(LauncherItem(folder: name, children: apps), at: min(original, result.count))
        }
        return result
    }
}

public struct LauncherLayoutBackup: Codable, Sendable {
    public let version: Int
    public let items: [LauncherItem]
    public let hiddenApps: [String]
    public let options: LauncherOptions
    public init(items: [LauncherItem], hiddenApps: [String], options: LauncherOptions) {
        version = 1; self.items = items; self.hiddenApps = hiddenApps; self.options = options
    }
    public func validate() throws {
        guard version == 1, items.count <= 10_000 else { throw CocoaError(.fileReadCorruptFile) }
        var seen = Set<String>()
        var count = 0
        for item in items {
            count += 1
            guard !item.id.isEmpty, seen.insert(item.id).inserted, !(item.appID != nil && item.children != nil), item.appID.map({ $0 == item.id && !$0.isEmpty }) ?? true else { throw CocoaError(.fileReadCorruptFile) }
            for child in item.children ?? [] {
                count += 1
                guard child.appID == child.id, !child.id.isEmpty, child.children == nil, seen.insert(child.id).inserted else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        guard count <= 10000 else { throw CocoaError(.fileReadCorruptFile) }
    }
}

public enum LauncherKeyboardNavigation {
    public static func next(current: Int?, step: Int, items: [LauncherItem]) -> Int? {
        guard !items.isEmpty else { return nil }
        guard let current else { return items.firstIndex { !$0.isEmptySlot } }
        var index = max(0, min(items.count - 1, current + step))
        let direction = step >= 0 ? 1 : -1
        while items.indices.contains(index) {
            if !items[index].isEmptySlot { return index }; index += direction
        }
        return items.indices.contains(current) && !items[current].isEmptySlot ? current : items.firstIndex { !$0.isEmptySlot }
    }
}
