import XCTest
@testable import HubCore

final class LauncherLayoutTests: XCTestCase {
    private let a = LauncherItem(appID: "a"), b = LauncherItem(appID: "b"), c = LauncherItem(appID: "c"), d = LauncherItem(appID: "d")
    func testPreferencesMigrateAndAllLauncherOptionsRoundTrip() throws {
        let old = try JSONDecoder().decode(HubPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(old.launcher.columns, 7); XCTAssertEqual(old.launcher.pageSize, 35)
        var p = old
        p.launcher.columns = 9; p.launcher.rows = 6; p.launcher.iconSize = 80; p.launcher.windowed = true
        p.launcher.scrolling = true; p.launcher.hideNames = true; p.launcher.sort = .lastUsed; p.launcher.descending = true
        p.launcher.folders = .first; p.launcher.appleApps = .last; p.launcher.sortFolderContents = true; p.launcher.searchHidden = true
        p.launcher.returnHomeAfter = 15; p.launcher.hotCorner = "topLeft"; p.launcher.pinch = "three"; p.launcher.background = "wallpaper"; p.launcher.screen = "active"; p.launcher.sourceFolders = ["/tmp/Apps"]
        let decoded = try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(decoded.launcher, p.launcher)
        XCTAssertEqual(decoded.launcher.pageSize, 54); XCTAssertEqual(decoded.launcher.folderPageSize, 27)
    }
    func testPartialConfigurationRetainsDefaultsAndClampsBrokenGrid() throws {
        let p = try JSONDecoder().decode(LauncherOptions.self, from: Data(#"{"columns":0,"rows":999,"iconSize":1000,"searchHidden":true}"#.utf8))
        XCTAssertEqual(p.columns, 4); XCTAssertEqual(p.rows, 8); XCTAssertEqual(p.iconSize, 128)
        XCTAssertEqual(p.sort, .custom); XCTAssertTrue(p.searchHidden)
    }
    func testBatchReorderIsAtomicPreservesVisualOrderAndCanExtractChildren() {
        let folder = LauncherItem(folder: "Tools", children: [b, c])
        let items = [a, folder, d]
        let result = LauncherLayout.move(["a", "c"], before: "d", after: true, items: items)
        XCTAssertEqual(result.map(\.id), [folder.id, "d", "a", "c"])
        XCTAssertEqual(result[0].children, [b])
        XCTAssertEqual(LauncherLayout.move(["a", "c"], before: "c", items: items), items)
        XCTAssertEqual(LauncherLayout.move(["missing"], before: "d", items: items), items)
        XCTAssertEqual(LauncherLayout.move(["a"], before: "missing", items: items), items)
    }
    func testBatchMovingIntoFolderCannotNestFoldersOrMoveParentIntoItself() {
        let folder = LauncherItem(folder: "Tools", children: [b, c])
        let items = [a, folder, d]
        let result = LauncherLayout.move(["a", "d"], before: "c", items: items)
        XCTAssertEqual(result.count, 1); XCTAssertEqual(result[0].children, [b, a, d, c])
        XCTAssertEqual(LauncherLayout.move([folder.id], before: "b", items: items), items)
    }
    func testBatchGroupingFlattensSelectedFoldersAndRemovesEmptiedParents() {
        let folder = LauncherItem(folder: "Tools", children: [b, c])
        let items = [a, folder, d]
        let group = LauncherLayout.group(["a", folder.id], into: nil, name: "New", items: items)
        XCTAssertEqual(group.count, 2); XCTAssertEqual(group[0].children, [a, b, c]); XCTAssertEqual(group[1], d)
        let merged = LauncherLayout.group(["b", "c"], into: "d", name: "New", items: items)
        XCTAssertEqual(merged.count, 2); XCTAssertEqual(merged[1].children, [d, b, c])
        XCTAssertEqual(LauncherLayout.group([folder.id], into: "b", name: "Bad", items: items), items)
        XCTAssertEqual(LauncherLayout.group(["missing"], into: "d", name: "Bad", items: items), items)
    }
    func testUngroupOnlySelectedFoldersAndKeepTheirPosition() {
        let one = LauncherItem(folder: "One", children: [a, b]), two = LauncherItem(folder: "Two", children: [c])
        XCTAssertEqual(LauncherLayout.ungroup([one.id], items: [one, d, two]), [a, b, d, two])
    }
    func testPresentationSortingDoesNotOverwriteCustomOrderAndSortsChildrenWhenRequested() {
        let apple = LauncherItem(appID: "com.apple.Example"), folder = LauncherItem(folder: "Folder", children: [b, a])
        let items = [d, folder, c, apple]
        let info: [String: LauncherAppDetails] = ["a": .init(name: "A"), "b": .init(name: "B"), "c": .init(name: "C"), "d": .init(name: "D"), "com.apple.Example": .init(name: "Z")]
        var p = LauncherOptions(); p.sort = .name; p.folders = .first; p.appleApps = .first; p.sortFolderContents = true
        let sorted = LauncherLayout.sorted(items, options: p, apps: info)
        XCTAssertEqual(sorted.map(\.id), [folder.id, apple.id, "c", "d"])
        XCTAssertEqual(sorted[0].children, [a, b]); XCTAssertEqual(items[1].children, [b, a])
        p.sort = .custom
        XCTAssertEqual(LauncherLayout.sorted(items, options: p, apps: info), items)
    }
    func testDateAndCategorySortingAndStableTies() {
        let info: [String: LauncherAppDetails] = [
            "a": .init(name: "Same", added: Date(timeIntervalSince1970: 5), lastUsed: Date(timeIntervalSince1970: 10), category: "Z"),
            "b": .init(name: "Same", added: Date(timeIntervalSince1970: 10), lastUsed: Date(timeIntervalSince1970: 5), category: "A"),
            "c": .init(name: "Same", added: Date(timeIntervalSince1970: 10), lastUsed: Date(timeIntervalSince1970: 5), category: "A")]
        var p = LauncherOptions(); p.sort = .added; p.descending = true
        XCTAssertEqual(LauncherLayout.sorted([c, a, b], options: p, apps: info), [c, b, a])
        p.sort = .lastUsed
        XCTAssertEqual(LauncherLayout.sorted([c, a, b], options: p, apps: info), [a, c, b])
        p.sort = .category; p.descending = false
        XCTAssertEqual(LauncherLayout.sorted([c, a, b], options: p, apps: info), [c, b, a])
    }
    func testReorganizeSelectedPagesPreservesUnselectedPageAndCompactsHoles() {
        var rules = LauncherOptions(); rules.sort = .name
        let info: [String: LauncherAppDetails] = ["a": .init(name: "A"), "b": .init(name: "B"), "c": .init(name: "C"), "d": .init(name: "D")]
        let input = [d, .emptySlot(), c, b, a]
        let output = LauncherLayout.reorganize(input, pageSize: 2, pages: [0, 2], acrossPages: true, ungroup: false, options: rules, apps: info)
        XCTAssertEqual(Array(output.prefix(4)), [a, d, c, b])
        XCTAssertEqual(output.count, 4)
        XCTAssertEqual(LauncherLayout.reorganize(input, pageSize: 2, pages: [99], acrossPages: true, ungroup: true, options: rules, apps: info), input)
    }
    func testUngroupExpansionKeepsFollowingPageIntactAndCustomOrderStable() {
        let folder = LauncherItem(folder: "Tools", children: [d, a, c])
        let input = [folder, .emptySlot(), b]
        let output = LauncherLayout.reorganize(input, pageSize: 2, pages: [0], acrossPages: false, ungroup: true, options: .init(), apps: [:])
        XCTAssertEqual(Array(output.prefix(3)), [d, a, c])
        XCTAssertTrue(output[3].isEmptySlot)
        XCTAssertEqual(output[4], b)
    }
    func testMixedFoldersWithApplePlacementProducesConsistentOrdering() {
        let apple = LauncherItem(appID: "com.apple.test")
        let folder = LauncherItem(folder: "B", children: [a])
        let info: [String: LauncherAppDetails] = ["a": .init(name: "A"), "com.apple.test": .init(name: "Z")]
        var rules = LauncherOptions(); rules.sort = .name; rules.appleApps = .first
        for input in [[a, folder, apple], [apple, a, folder], [folder, apple, a]] {
            XCTAssertEqual(LauncherLayout.sorted(input, options: rules, apps: info), [apple, a, folder])
        }
        rules.sort = .custom
        XCTAssertEqual(LauncherLayout.sorted([folder, a, apple], options: rules, apps: info, arrangeCustom: true), [apple, folder, a])
    }
    func testAliasesAndEmptyPageSlotsSurviveRescansAndBackups() throws {
        var alias = a; alias.title = "Alias"
        let empty = LauncherItem.emptySlot()
        let items = [alias, empty, LauncherItem(folder: "Folder", children: [b])]
        XCTAssertEqual(LauncherOrganizer.reconcile(items, available: ["a", "b"]), items)
        let backup = LauncherLayoutBackup(items: items, hiddenApps: ["b"], options: .init())
        let decoded = try JSONDecoder().decode(LauncherLayoutBackup.self, from: JSONEncoder().encode(backup))
        try decoded.validate(); XCTAssertEqual(decoded.items, items); XCTAssertEqual(decoded.hiddenApps, ["b"])
        XCTAssertThrowsError(try LauncherLayoutBackup(items: [a, a], hiddenApps: [], options: .init()).validate())
        let nested = LauncherItem(folder: "Bad", children: [LauncherItem(folder: "Nested", children: [b])])
        XCTAssertThrowsError(try LauncherLayoutBackup(items: [nested], hiddenApps: [], options: .init()).validate())
    }
}
