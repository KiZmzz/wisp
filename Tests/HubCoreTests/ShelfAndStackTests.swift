import XCTest
@testable import HubCore

final class ShelfAndStackTests: XCTestCase {

    // MARK: - Shelf

    func testAddingPutsTheNewestFirstAndMovesRepeatsToTheFront() {
        var items = ShelfStore.adding(["/tmp/a.txt", "/tmp/b.txt"], to: [])
        XCTAssertEqual(items.map(\.path), ["/tmp/b.txt", "/tmp/a.txt"])
        // Dragging the same file again should not duplicate it.
        items = ShelfStore.adding(["/tmp/a.txt"], to: items)
        XCTAssertEqual(items.map(\.path), ["/tmp/a.txt", "/tmp/b.txt"])
        XCTAssertEqual(items.count, 2)
    }

    func testAddingIgnoresEmptyPathsAndCapsTheShelf() {
        XCTAssertTrue(ShelfStore.adding([""], to: []).isEmpty)
        let many = (0..<(ShelfStore.limit + 12)).map { "/tmp/file-\($0)" }
        XCTAssertEqual(ShelfStore.adding(many, to: []).count, ShelfStore.limit)
    }

    func testRemovingAndPruning() {
        // adding() inserts each new path at the front, so the list reads c, b, a.
        let items = ShelfStore.adding(["/tmp/a", "/tmp/b", "/tmp/c"], to: [])
        XCTAssertEqual(items.map(\.path), ["/tmp/c", "/tmp/b", "/tmp/a"])
        XCTAssertEqual(ShelfStore.removing([items[0].id], from: items).map(\.path), ["/tmp/b", "/tmp/a"])
        XCTAssertEqual(ShelfStore.pruning(items) { $0 != "/tmp/b" }.map(\.path), ["/tmp/c", "/tmp/a"])
    }

    func testMovingReordersAndFallsBackToTheEnd() {
        let items = ShelfStore.adding(["/tmp/a", "/tmp/b", "/tmp/c"], to: [])
        let moved = ShelfStore.moving(items[2].id, before: items[0].id, in: items)
        XCTAssertEqual(moved.map(\.path), ["/tmp/a", "/tmp/c", "/tmp/b"])
        let end = ShelfStore.moving(items[0].id, before: nil, in: items)
        XCTAssertEqual(end.map(\.path), ["/tmp/b", "/tmp/a", "/tmp/c"])
        XCTAssertEqual(ShelfStore.moving("missing", before: items[0].id, in: items).map(\.path), items.map(\.path))
    }

    func testShelfItemsRoundTripThroughJSON() throws {
        let items = ShelfStore.adding(["/tmp/报告.pdf"], to: [])
        let restored = try JSONDecoder().decode([ShelfItem].self, from: JSONEncoder().encode(items))
        XCTAssertEqual(restored, items)
        XCTAssertEqual(restored.first?.name, "报告.pdf")
    }

    // MARK: - Dock stacks

    private func makeFolder(_ files: [(String, TimeInterval)]) throws -> DockStack {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("stack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, age) in files {
            let url = root.appendingPathComponent(name)
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return DockStack(path: root.path)
    }

    func testStackListsNewestFirstAndSkipsFinderCruft() throws {
        let stack = try makeFolder([("old.txt", 3600), ("new.txt", 60), (".DS_Store", 1)])
        XCTAssertEqual(DockStackReader.contents(of: stack).map(\.lastPathComponent), ["new.txt", "old.txt"])
    }

    func testStackHonoursTheLimitAndSurvivesAMissingFolder() throws {
        let stack = try makeFolder((0..<30).map { ("file-\($0).txt", TimeInterval($0)) })
        XCTAssertEqual(DockStackReader.contents(of: stack).count, DockStackReader.limit)
        XCTAssertTrue(DockStackReader.contents(of: DockStack(path: "/nope/\(UUID().uuidString)")).isEmpty)
    }

    func testTogglingStacksKeepsOrderAndDeduplicates() {
        var stacks = DockStackReader.toggling("/Users/me/Downloads", in: [])
        XCTAssertEqual(stacks, ["/Users/me/Downloads"])
        stacks = DockStackReader.toggling("/Users/me/Desktop", in: stacks)
        XCTAssertEqual(stacks, ["/Users/me/Downloads", "/Users/me/Desktop"])
        stacks = DockStackReader.toggling("/Users/me/Downloads", in: stacks)
        XCTAssertEqual(stacks, ["/Users/me/Desktop"])
    }

    func testResolveDropsPathsThatAreNoLongerFolders() {
        let stacks = DockStackReader.resolve(["/a", "/b", "/c"]) { $0 != "/b" }
        XCTAssertEqual(stacks.map(\.path), ["/a", "/c"])
        XCTAssertEqual(stacks.first?.name, "a")
    }

    // MARK: - Dock ordering

    func testPinningInsertsBeforeTheTargetAndMovesExistingEntries() {
        XCTAssertEqual(DockOrdering.inserting("x", before: nil, into: ["a", "b"]), ["a", "b", "x"])
        XCTAssertEqual(DockOrdering.inserting("x", before: "b", into: ["a", "b"]), ["a", "x", "b"])
        XCTAssertEqual(DockOrdering.inserting("x", before: "a", into: ["a", "b"]), ["x", "a", "b"])
        // Already pinned: the drag moves it rather than adding a second copy.
        XCTAssertEqual(DockOrdering.inserting("c", before: "a", into: ["a", "b", "c"]), ["c", "a", "b"])
        XCTAssertEqual(DockOrdering.inserting("c", before: "b", into: ["a", "b", "c"]), ["a", "c", "b"])
        XCTAssertEqual(DockOrdering.inserting("a", before: "a", into: ["a", "b"]), ["a", "b"], "dropping on itself is a no-op")
        XCTAssertEqual(DockOrdering.inserting("x", before: "gone", into: ["a"]), ["a", "x"], "an unknown target appends")
    }

    // MARK: - Recency

    func testRecencyPutsRecentlyUsedFirstAndLeavesTheRestAlone() {
        let items = ["a", "b", "c", "d"]
        let now = Date()
        XCTAssertEqual(Recency.ordered(items, id: { $0 }, lastUsed: ["c": now, "a": now.addingTimeInterval(-60)]), ["c", "a", "b", "d"])
        XCTAssertEqual(Recency.ordered(items, id: { $0 }, lastUsed: [:]), items, "no usage data keeps the original order")
        XCTAssertEqual(Recency.ordered(items, id: { $0 }, lastUsed: ["d": now]), ["d", "a", "b", "c"])
    }
}
