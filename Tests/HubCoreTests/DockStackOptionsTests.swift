import XCTest
@testable import HubCore

/// PrimoDock's stack options: two view styles, three sort orders, a cap — and the two
/// states of the Trash, which in PrimoDock is only ever a boolean.
final class DockStackOptionsTests: XCTestCase {
    private func makeFolder(_ files: [(name: String, added: TimeInterval, modified: TimeInterval)]) throws -> DockStack {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("stack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for file in files {
            let url = root.appendingPathComponent(file.name)
            try Data("x".utf8).write(to: url)
            // Only the creation date can be set; `addedToDirectoryDate` is assigned by the
            // file system at write time and is what "Date Added" actually reports.
            try FileManager.default.setAttributes(
                [.creationDate: Date(timeIntervalSinceNow: -file.added),
                 .modificationDate: Date(timeIntervalSinceNow: -file.modified)],
                ofItemAtPath: url.path
            )
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return DockStack(path: root.path)
    }

    func testSearchMatchesTheNameWithoutTheAppSuffix() {
        let chrome = DockStackItem(path: "/Apps/Google Chrome.app", name: "Google Chrome.app", kind: "APP", dateAdded: .distantPast, isDirectory: false)
        let notes = DockStackItem(path: "/Apps/Notes.txt", name: "Notes.txt", kind: "TXT", dateAdded: .distantPast, isDirectory: false)
        XCTAssertEqual(DockStackReader.matching([chrome, notes], query: "  chrome ").map(\.name), ["Google Chrome.app"])
        XCTAssertEqual(DockStackReader.matching([chrome, notes], query: "   ").count, 2)
        XCTAssertTrue(DockStackReader.matching([chrome, notes], query: "zzz").isEmpty)
        XCTAssertEqual(DockStackReader.matching([chrome], query: "谷歌", displayName: { _ in "谷歌浏览器" }).count, 1)
    }
    func testSortByNameAndByKind() throws {
        let stack = try makeFolder([("b.txt", 10, 10), ("a.txt", 20, 20), ("c.md", 30, 30)])
        let byName = DockStackReader.items(of: stack, options: DockStackOptions(sortOrder: .name))
        XCTAssertEqual(byName.map(\.name), ["a.txt", "b.txt", "c.md"])
        let byKind = DockStackReader.items(of: stack, options: DockStackOptions(sortOrder: .kind))
        // MD before TXT, and within a kind the name decides.
        XCTAssertEqual(byKind.map(\.kind), ["MD", "TXT", "TXT"])
        XCTAssertEqual(byKind.map(\.name), ["c.md", "a.txt", "b.txt"])
    }

    func testKindSortPutsFoldersFirst() throws {
        let stack = try makeFolder([("z.txt", 10, 10), ("y.txt", 20, 20)])
        let folder = stack.url.appendingPathComponent("a-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let items = DockStackReader.items(of: stack, options: DockStackOptions(sortOrder: .kind))
        XCTAssertEqual(items.first?.isDirectory, true)
        XCTAssertEqual(items.first?.kind, "Folder")
        XCTAssertEqual(items.first?.name, "a-folder")
    }

    func testDateAddedIsTheDefaultAndPutsTheNewestFirst() throws {
        let stack = try makeFolder([("older.txt", 600, 1), ("newer.txt", 5, 500)])
        let items = DockStackReader.items(of: stack, options: DockStackOptions())
        XCTAssertEqual(DockStackOptions().sortOrder, .dateAdded)
        XCTAssertEqual(items.map(\.name), ["newer.txt", "older.txt"])
    }

    /// The legacy call orders by modification time, the newer one by "date added". A file
    /// that landed recently but has not been touched since is exactly where they disagree,
    /// so they must not be the same code path.
    func testContentsAndItemsUseDifferentOrderingKeys() throws {
        // "edited.txt" landed long ago but was modified most recently.
        let stack = try makeFolder([("edited.txt", 600, 1), ("arrived.txt", 5, 500)])
        XCTAssertEqual(DockStackReader.contents(of: stack).map(\.lastPathComponent), ["edited.txt", "arrived.txt"])
        let byAdded = DockStackReader.items(of: stack, options: DockStackOptions(sortOrder: .dateAdded))
        XCTAssertEqual(byAdded.map(\.name), ["arrived.txt", "edited.txt"])
    }

    func testLimitIsClampedAndApplied() throws {
        let stack = try makeFolder((0..<30).map { ("file-\($0).txt", TimeInterval($0), TimeInterval($0)) })
        // By default, showAll is on so folders like /Applications display every item.
        XCTAssertTrue(DockStackOptions().showAll)
        XCTAssertEqual(DockStackReader.items(of: stack, options: DockStackOptions()).count, 30)
        // Explicit limit disables showAll and clamps to 4...500.
        XCTAssertEqual(DockStackReader.items(of: stack, options: DockStackOptions(limit: 6)).count, 6)
        XCTAssertEqual(DockStackOptions(limit: 1).limit, 4)
        XCTAssertEqual(DockStackOptions(limit: 999).limit, DockStackOptions.maxLimit)
        XCTAssertEqual(DockStackReader.items(of: stack, options: DockStackOptions(limit: 9999)).count, 30)
    }

    func testHalfWrittenDownloadsStayOutOfTheList() throws {
        let stack = try makeFolder([("done.zip", 10, 10), ("going.zip.crdownload", 5, 5), ("x.part", 4, 4)])
        let names = DockStackReader.items(of: stack, options: DockStackOptions()).map(\.name)
        XCTAssertEqual(names, ["done.zip"])
        XCTAssertTrue(DockStackReader.isPartial(URL(fileURLWithPath: "/tmp/a.crdownload")))
        XCTAssertFalse(DockStackReader.isPartial(URL(fileURLWithPath: "/tmp/a.zip")))
        // The raw call can still see everything, which is what a test or a repair wants.
        XCTAssertEqual(DockStackReader.items(of: stack, options: DockStackOptions(), includePartial: true).count, 3)
    }

    /// `addedToDirectoryDate` is assigned by the file system when the entry lands, and
    /// cannot be set afterwards, so this test creates the files in real time around the
    /// marker rather than trying to forge their timestamps.
    func testNewCountOnlyCountsWhatArrivedAfterTheMarker() throws {
        let stack = try makeFolder([("older.txt", 3600, 3600)])
        Thread.sleep(forTimeInterval: 0.05)
        let marker = Date()
        Thread.sleep(forTimeInterval: 0.05)
        try Data("x".utf8).write(to: stack.url.appendingPathComponent("newer.txt"))

        XCTAssertEqual(DockStackReader.newCount(of: stack, since: marker), 1)
        XCTAssertEqual(DockStackReader.newCount(of: stack, since: Date(timeIntervalSinceNow: -7200)), 2)
        // A marker after everything counts nothing.
        XCTAssertEqual(DockStackReader.newCount(of: stack, since: Date(timeIntervalSinceNow: 60)), 0)
        // Unfinished downloads never count.
        let partial = try makeFolder([("going.zip.crdownload", 1, 1)])
        XCTAssertEqual(DockStackReader.newCount(of: partial, since: Date(timeIntervalSinceNow: -600)), 0)
    }

    func testOptionsDecodeFieldByFieldAndClamp() throws {
        let partial = try JSONDecoder().decode(DockStackOptions.self, from: Data(#"{"viewStyle":"list"}"#.utf8))
        XCTAssertEqual(partial.viewStyle, .list)
        XCTAssertEqual(partial.sortOrder, .dateAdded)
        XCTAssertEqual(partial.limit, DockStackReader.limit)
        let broken = try JSONDecoder().decode(DockStackOptions.self, from: Data(#"{"viewStyle":"nope","limit":900}"#.utf8))
        XCTAssertEqual(broken.viewStyle, .grid)
        XCTAssertEqual(broken.limit, DockStackOptions.maxLimit)
        XCTAssertTrue(broken.showAll)
        let empty = try JSONDecoder().decode(DockStackOptions.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, DockStackOptions())
    }

    func testPreferencesFallBackToTheSharedDefault() {
        var value = HubPreferences()
        XCTAssertEqual(value.stackOptions(for: "/tmp/a"), value.dockStackDefaults)
        value.dockStackDefaults = DockStackOptions(viewStyle: .list, sortOrder: .name, limit: 12)
        XCTAssertEqual(value.stackOptions(for: "/tmp/a").viewStyle, .list)
        // A per-folder choice wins, and is clamped on the way in.
        value.setStackOptions(DockStackOptions(viewStyle: .grid, sortOrder: .kind, limit: 2), for: "/tmp/a")
        XCTAssertEqual(value.stackOptions(for: "/tmp/a").limit, 4)
        XCTAssertEqual(value.stackOptions(for: "/tmp/a").sortOrder, .kind)
        XCTAssertEqual(value.stackOptions(for: "/tmp/b").viewStyle, .list)
    }

    func testStackOptionsSurviveARoundTrip() throws {
        var value = HubPreferences()
        value.dockStackDefaults = DockStackOptions(viewStyle: .list, sortOrder: .kind, limit: 8)
        value.setStackOptions(DockStackOptions(viewStyle: .grid, sortOrder: .name, limit: 16), for: "/tmp/a")
        value.dockStackSeen = ["/tmp/a": Date(timeIntervalSince1970: 1_700_000_000)]
        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(HubPreferences.self, from: data)
        XCTAssertEqual(decoded.dockStackDefaults, value.dockStackDefaults)
        XCTAssertEqual(decoded.stackOptions(for: "/tmp/a").limit, 16)
        XCTAssertEqual(decoded.dockStackSeen["/tmp/a"], Date(timeIntervalSince1970: 1_700_000_000))
    }
}

/// The Trash is two-state in PrimoDock: `TrashWatcher.isFull` is a `Bool` and there is no
/// count anywhere in the binary.
final class TrashFoldersTests: XCTestCase {
    private func makeBin(_ names: [String]) throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("trash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for name in names { try Data("x".utf8).write(to: root.appendingPathComponent(name)) }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testEmptyAndFull() throws {
        let empty = try makeBin([])
        let full = try makeBin(["a.txt"])
        XCTAssertFalse(TrashFolders.isFull(in: [empty]))
        XCTAssertTrue(TrashFolders.isFull(in: [full]))
        // Any one bin having something makes the tile read as full.
        XCTAssertTrue(TrashFolders.isFull(in: [empty, full]))
        XCTAssertFalse(TrashFolders.isFull(in: []))
        // Finder cruft alone does not count as "there is something in the bin".
        let cruft = try makeBin([".DS_Store", ".localized"])
        XCTAssertFalse(TrashFolders.isFull(in: [cruft]))
    }

    /// macOS gates `~/.Trash` behind Full Disk Access. "I could not look" must never be
    /// reported as "it is empty" — that is the difference between the two below.
    func testUnreadableIsNotTheSameAsEmpty() throws {
        let empty = try makeBin([])
        XCTAssertEqual(TrashFolders.state(in: [empty]), .empty)
        // Nothing we could even confirm exists: we have no answer, so we do not guess one.
        let missing = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("no-such-bin-\(UUID().uuidString)")
        XCTAssertEqual(TrashFolders.state(in: [missing]), .unreadable)
        XCTAssertEqual(TrashFolders.state(in: []), .unreadable)
        // A bin that does not exist is not a bin we failed to read: the one we could read
        // was empty, and that settles it.
        XCTAssertEqual(TrashFolders.state(in: [empty, missing]), .empty)
        let full = try makeBin(["a.txt"])
        XCTAssertEqual(TrashFolders.state(in: [empty, missing, full]), .full)
    }

    /// A directory that exists but cannot be listed is the case macOS creates with
    /// `~/.Trash` and no Full Disk Access.
    func testAnUnreadableBinReportsUnreadable() throws {
        let bin = try makeBin(["secret.txt"])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: bin.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path) }
        let readable = (try? FileManager.default.contentsOfDirectory(atPath: bin.path)) != nil
        guard !readable else { throw XCTSkip("running as a user that ignores directory permissions") }
        XCTAssertEqual(TrashFolders.state(in: [bin]), .unreadable)
    }

    /// The real Trash on a machine without Full Disk Access must report `unreadable`
    /// rather than a confident "empty". On a machine that has granted it, the state is a
    /// real answer, so either outcome is acceptable — a cheerful `empty` is not, unless it
    /// could actually be read.
    func testRealTrashIsNeverClaimedEmptyWhenItCannotBeRead() {
        let folders = TrashFolders.urls()
        guard let first = folders.first else { return XCTFail("no Trash resolved") }
        let readable = (try? FileManager.default.contentsOfDirectory(atPath: first.path)) != nil
        let state = TrashFolders.state()
        if readable {
            XCTAssertNotEqual(state, .unreadable)
        } else {
            XCTAssertEqual(state, .unreadable, "claimed a state it could not have read")
        }
    }

    func testUserTrashIsResolvedFromTheHomeDirectory() {
        let trash = TrashFolders.userTrash()
        XCTAssertEqual(trash.lastPathComponent, ".Trash")
        XCTAssertTrue(trash.path.hasPrefix("/"))
        XCTAssertTrue(trash.path.hasSuffix("/.Trash"))
    }

    /// "Empty Trash" must only ever offer up entries inside the Trash it resolved.
    func testContentsOfUserTrashStaysInsideTheTrash() {
        let trash = TrashFolders.userTrash()
        for url in TrashFolders.contentsOfUserTrash() {
            XCTAssertTrue(url.standardizedFileURL.path.hasPrefix(trash.path + "/"), "escaped: \(url.path)")
        }
    }
}
