import Foundation

/// A folder shown as a stack in the app bar, the way the system Dock does it.
public struct DockStack: Equatable, Identifiable, Sendable {
    public let path: String
    public init(path: String) { self.path = path }
    public var id: String { path }
    public var name: String { (path as NSString).lastPathComponent }
    public var url: URL { URL(fileURLWithPath: path) }
}

/// How a stack is shown, sorted and capped.
///
/// PrimoDock's `StackOptions` has exactly two view styles and exactly three sort orders —
/// the count is proved by the `Picker` generics in `FolderStackView.header`
/// (`TupleView<(tag, tag)>` and `TupleView<(tag, tag, tag)>`) and the names come from the
/// `View as` / `Grid` / `List` / `Sort by` / `Name` / `Kind` / `Date Added` strings. The
/// cap is a real setting there too (`List at most`) but its number is not in the binary,
/// so the default below is our own.
public struct DockStackOptions: Codable, Equatable, Sendable {
    public enum ViewStyle: String, Codable, CaseIterable, Identifiable, Sendable {
        case grid, list
        public var id: String { rawValue }
    }
    public enum SortOrder: String, Codable, CaseIterable, Identifiable, Sendable {
        case name, kind, dateAdded
        public var id: String { rawValue }
    }
    public var viewStyle: ViewStyle
    public var sortOrder: SortOrder
    public var limit: Int
    /// Matches macOS System Dock folder grids: show every item in a scrollable grid by default.
    public var showAll: Bool

    public init(viewStyle: ViewStyle = .grid, sortOrder: SortOrder = .dateAdded) {
        self.viewStyle = viewStyle
        self.sortOrder = sortOrder
        self.limit = DockStackReader.limit
        self.showAll = true
    }

    public init(viewStyle: ViewStyle = .grid, sortOrder: SortOrder = .dateAdded, limit: Int, showAll: Bool = false) {
        self.viewStyle = viewStyle
        self.sortOrder = sortOrder
        self.limit = DockStackOptions.clamp(limit)
        self.showAll = showAll
    }

    private enum CodingKeys: String, CodingKey { case viewStyle, sortOrder, limit, showAll }

    /// Decoded field by field so a stack stored by an earlier build keeps its view/sort
    /// choices and automatically upgrades to showing all items like the system Dock.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        viewStyle = (try? container.decodeIfPresent(ViewStyle.self, forKey: .viewStyle)) ?? .grid
        sortOrder = (try? container.decodeIfPresent(SortOrder.self, forKey: .sortOrder)) ?? .dateAdded
        limit = DockStackOptions.clamp((try? container.decodeIfPresent(Int.self, forKey: .limit)) ?? DockStackReader.limit)
        showAll = (try? container.decodeIfPresent(Bool.self, forKey: .showAll)) ?? true
    }

    /// Maximum explicit cap when "show all" is turned off.
    public static let maxLimit = 500
    /// Keep an explicit cap inside a sane range.
    public static func clamp(_ limit: Int) -> Int { min(maxLimit, max(4, limit)) }
}

/// One entry inside a stack. PrimoDock's `StackItem` carries `path`, `name`, `kind`,
/// `dateAdded` and `isDirectory`; the same five live here.
public struct DockStackItem: Equatable, Identifiable, Sendable {
    public var path: String
    public var name: String
    public var kind: String
    public var dateAdded: Date
    public var isDirectory: Bool
    public var id: String { path }
    public var url: URL { URL(fileURLWithPath: path) }
    public init(path: String, name: String, kind: String, dateAdded: Date, isDirectory: Bool) {
        self.path = path; self.name = name; self.kind = kind
        self.dateAdded = dateAdded; self.isDirectory = isDirectory
    }
}

public enum DockStackReader {
    public static let limit = 24
    /// Files the Finder hides anyway.
    static let ignoredNames: Set<String> = [".DS_Store", ".localized", ".Trashes"]

    /// Suffixes a browser leaves on a file it is still writing. PrimoDock's wording is
    /// "a half-written download stays out of the roll until the browser is done with it";
    /// the exact list is not in the binary, so this one is ours.
    static let partialSuffixes: Set<String> = ["download", "crdownload", "part", "partial", "opdownload", "!ut"]

    /// Is this file still arriving? A name a browser reserves counts as unfinished.
    public static func isPartial(_ url: URL) -> Bool {
        partialSuffixes.contains(url.pathExtension.lowercased())
    }

    /// Newest first by **modification** time: a stack is usually about "what just changed".
    ///
    /// This is the long-standing behaviour and the README documents it, so it keeps its own
    /// ordering key. `items(of:options:)` is the newer, richer API and sorts by
    /// `dateAdded` — when the entry landed in the folder — which is what PrimoDock's
    /// `StackItem.dateAdded` means. The two keys differ for a file that was copied in long
    /// ago and edited since, so they are deliberately not the same call.
    public static func contents(of stack: DockStack, limit: Int = limit) -> [URL] {
        guard limit > 0 else { return [] }
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: stack.url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        let dated: [(url: URL, date: Date)] = entries.filter { !ignoredNames.contains($0.lastPathComponent) }.map { url in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            return (url, date)
        }
        let ordered = dated.sorted { left, right in
            left.date == right.date ? left.url.lastPathComponent < right.url.lastPathComponent : left.date > right.date
        }
        return ordered.prefix(limit).map(\.url)
    }

    /// The stack's entries, ordered and capped the way the user asked.
    public static func items(
        of stack: DockStack,
        options: DockStackOptions,
        fileManager: FileManager = .default,
        includePartial: Bool = false
    ) -> [DockStackItem] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey, .isDirectoryKey]
        guard let entries = try? fileManager.contentsOfDirectory(
            at: stack.url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) else { return [] }
        let mapped: [DockStackItem] = entries.compactMap { url in
            guard !ignoredNames.contains(url.lastPathComponent) else { return nil }
            if !includePartial, isPartial(url) { return nil }
            let values = try? url.resourceValues(forKeys: keys)
            let date = values?.addedToDirectoryDate ?? values?.creationDate ?? values?.contentModificationDate ?? .distantPast
            let isDirectory = values?.isDirectory ?? false
            return DockStackItem(
                path: url.path,
                name: url.lastPathComponent,
                kind: isDirectory ? "Folder" : (url.pathExtension.isEmpty ? "File" : url.pathExtension.uppercased()),
                dateAdded: date,
                isDirectory: isDirectory
            )
        }
        let ordered = sorted(mapped, by: options.sortOrder)
        if options.showAll { return Array(ordered.prefix(2000)) }
        let cap = DockStackOptions.clamp(options.limit)
        return Array(ordered.prefix(cap))
    }

    /// Items whose file name or display name contains `query`.
    ///
    /// An empty query returns the list unchanged. Matching is case-insensitive and
    /// ignores the `.app` suffix, so a search for the name on the icon finds the file.
    public static func matching(_ items: [DockStackItem], query: String, displayName: (DockStackItem) -> String = { $0.name }) -> [DockStackItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        return items.filter { item in
            let file = (item.name as NSString).deletingPathExtension
            return item.name.localizedStandardContains(trimmed)
                || file.localizedStandardContains(trimmed)
                || displayName(item).localizedStandardContains(trimmed)
        }
    }

    /// Name and kind read top-down; "Date Added" puts the newest first, because a stack is
    /// normally about what just landed there. Ties always fall back to the name so the
    /// list never reshuffles between two reads of an unchanged folder.
    public static func sorted(_ items: [DockStackItem], by order: DockStackOptions.SortOrder) -> [DockStackItem] {
        let byName: (DockStackItem, DockStackItem) -> Bool = { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        switch order {
        case .dateAdded:
            return items.sorted { left, right in
                left.dateAdded == right.dateAdded ? byName(left, right) : left.dateAdded > right.dateAdded
            }
        case .name:
            return items.sorted(by: byName)
        case .kind:
            return items.sorted { left, right in
                if left.isDirectory != right.isDirectory { return left.isDirectory }
                return left.kind == right.kind ? byName(left, right) : left.kind.localizedStandardCompare(right.kind) == .orderedAscending
            }
        }
    }

    /// How many entries landed after `since`. A stack's badge counts what arrived while the
    /// user was not looking, which is exactly `DownloadsWatcher.newCount` in PrimoDock; the
    /// count clears when the stack is opened.
    public static func newCount(of stack: DockStack, since: Date, fileManager: FileManager = .default) -> Int {
        let keys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey]
        guard let entries = try? fileManager.contentsOfDirectory(
            at: stack.url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) else { return 0 }
        return entries.reduce(into: 0) { total, url in
            guard !ignoredNames.contains(url.lastPathComponent), !isPartial(url) else { return }
            let values = try? url.resourceValues(forKeys: keys)
            let date = values?.addedToDirectoryDate ?? values?.creationDate ?? values?.contentModificationDate ?? .distantPast
            if date > since { total += 1 }
        }
    }

    /// Adds or removes a folder, keeping the order the user chose.
    public static func toggling(_ path: String, in stacks: [String]) -> [String] {
        stacks.contains(path) ? stacks.filter { $0 != path } : stacks + [path]
    }

    /// Resolves the stored paths, dropping anything that is no longer a folder.
    public static func resolve(_ paths: [String], isDirectory: (String) -> Bool) -> [DockStack] {
        paths.filter(isDirectory).map(DockStack.init(path:))
    }
}

/// The three things the Trash tile can honestly say. PrimoDock's `TrashWatcher` has only
/// full or empty; `unreadable` exists here because macOS gates `~/.Trash` behind Full Disk
/// Access, and a tile that shows "empty" when it cannot see inside would be lying.
public enum TrashState: Equatable, Sendable {
    case empty
    case full
    /// The bin exists but could not be listed — Full Disk Access has not been granted.
    case unreadable
}

/// Which folders the Trash actually covers.
///
/// PrimoDock has a `TrashFolders` type, and a Mac has more than one Trash: the user's own
/// plus a `.Trashes/<uid>` on every mounted volume. Reading all of them is what makes the
/// tile say "there is something in the bin" correctly after deleting from an external disk.
public enum TrashFolders {
    static let ignoredNames: Set<String> = [".DS_Store", ".localized"]

    public static func urls(fileManager: FileManager = .default) -> [URL] {
        var result = [userTrash(fileManager: fileManager)]
        let uid = getuid()
        let volumes = (try? fileManager.contentsOfDirectory(
            at: URL(fileURLWithPath: "/Volumes"), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        for volume in volumes {
            let trashes = volume.appendingPathComponent(".Trashes").appendingPathComponent(String(uid))
            var directory: ObjCBool = false
            if fileManager.fileExists(atPath: trashes.path, isDirectory: &directory), directory.boolValue {
                result.append(trashes)
            }
        }
        return result
    }

    /// The user's own Trash, resolved from the home directory rather than hard-coded.
    public static func userTrash(fileManager: FileManager = .default) -> URL {
        fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".Trash").standardizedFileURL
    }

    /// `TrashWatcher.isFull`. PrimoDock only ever knows full or empty — there is no count
    /// anywhere in it, which is why the tile is a two-state drawing rather than a badge.
    ///
    /// `~/.Trash` is protected: without Full Disk Access it cannot be listed at all, and
    /// that is not the same thing as being empty. Reporting `.unreadable` keeps the tile
    /// from quietly claiming the bin is empty when we simply cannot see inside it.
    public static func isFull(fileManager: FileManager = .default) -> Bool {
        state(fileManager: fileManager) == .full
    }

    public static func isFull(in folders: [URL], fileManager: FileManager = .default) -> Bool {
        state(in: folders, fileManager: fileManager) == .full
    }

    public static func state(fileManager: FileManager = .default) -> TrashState {
        state(in: urls(fileManager: fileManager), fileManager: fileManager)
    }

    /// The state check over an explicit set of bins, so it can be exercised without reading
    /// the real Trash.
    public static func state(in folders: [URL], fileManager: FileManager = .default) -> TrashState {
        var sawFolder = false, sawEntry = false, sawUnreadable = false
        for url in folders {
            var directory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else { continue }
            sawFolder = true
            guard let entries = try? fileManager.contentsOfDirectory(atPath: url.path) else {
                sawUnreadable = true
                continue
            }
            if entries.contains(where: { !$0.hasPrefix(".") }) { sawEntry = true }
        }
        if sawEntry { return .full }
        // At least one bin we could not look inside, and nothing found in the ones we could.
        if sawUnreadable || !sawFolder { return .unreadable }
        return .empty
    }

    /// Everything in the user's own Trash, for "Empty Trash". Only the home Trash is
    /// emptied; per-volume Trashes belong to the system.
    public static func contentsOfUserTrash(fileManager: FileManager = .default) -> [URL] {
        let trash = userTrash(fileManager: fileManager)
        // Never walk outside the user's own Trash, whatever the home directory resolves to.
        guard trash.lastPathComponent == ".Trash", trash.path.hasPrefix("/") else { return [] }
        let entries = (try? fileManager.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil, options: [])) ?? []
        return entries.filter { !ignoredNames.contains($0.lastPathComponent) }
    }
}
