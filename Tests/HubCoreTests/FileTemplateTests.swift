import XCTest
@testable import HubCore

final class FileTemplateTests: XCTestCase {
    func testCatalogueIdsAreUniqueAndEveryEntryHasAnIcon() {
        let ids = FileTemplateCatalog.all.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        for template in FileTemplateCatalog.all {
            XCTAssertFalse(template.symbol.isEmpty, "\(template.id) needs a menu icon")
            XCTAssertFalse(template.titleZh.isEmpty); XCTAssertFalse(template.titleEn.isEmpty)
        }
    }

    func testShippedSelectionExistsInTheCatalogue() {
        for id in FileTemplateCatalog.defaults { XCTAssertNotNil(FileTemplateCatalog.template(id)) }
        XCTAssertEqual(HubPreferences().fileTemplates, FileTemplateCatalog.defaults)
    }

    func testOrderFollowsTheCatalogueRatherThanTheStoredOrder() {
        XCTAssertEqual(FileTemplateCatalog.order(["html", "txt", "md"]), ["txt", "md", "html"])
        XCTAssertEqual(FileTemplateCatalog.order(["txt", "txt"]), ["txt"])
        XCTAssertEqual(FileTemplateCatalog.order(["nope", "md"]), ["md"])
    }

    func testTogglingKeepsCatalogueOrderAndSurvivesDecoding() throws {
        var preferences = HubPreferences()
        preferences.setFileTemplate("py", enabled: true)
        preferences.setFileTemplate("css", enabled: true)
        XCTAssertEqual(preferences.fileTemplates, ["txt", "md", "json", "html", "css", "py"])
        preferences.setFileTemplate("md", enabled: false)
        XCTAssertEqual(preferences.enabledFileTemplates.map(\.id), ["txt", "json", "html", "css", "py"])
        let restored = try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertEqual(restored.fileTemplates, preferences.fileTemplates)
    }

    func testUnknownStoredIdsAreDroppedOnLoad() throws {
        let json = #"{"fileTemplates":["txt","gone","py"]}"#
        let preferences = try JSONDecoder().decode(HubPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(preferences.enabledFileTemplates.map(\.id), ["txt", "py"])
    }

    func testTemplateBodySubstitutesTheName() {
        XCTAssertEqual(FileTemplateCatalog.template("md")!.body(stem: "笔记"), "# 笔记\n")
        XCTAssertEqual(FileTemplateCatalog.template("txt")!.body(stem: "anything"), "")
        XCTAssertTrue(FileTemplateCatalog.template("html")!.body(stem: "页面").contains("<title>页面</title>"))
    }

    func testPreferencesFromAnEarlierBuildGetTheShippedFileTypesAndSnapDefaults() throws {
        let json = #"{"language":"en"}"#
        let preferences = try JSONDecoder().decode(HubPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(preferences.fileTemplates, FileTemplateCatalog.defaults)
        XCTAssertTrue(preferences.snapOnDrag)
        XCTAssertFalse(preferences.snapRequiresOption)
    }
}
