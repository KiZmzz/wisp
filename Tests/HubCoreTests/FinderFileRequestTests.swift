import XCTest
@testable import HubCore

final class FinderFileRequestTests: XCTestCase {
    private func url(_ action: String, paths: [String] = [], directory: String = "/tmp/测试 目录", token: String = "capability", extra: [(String, String)] = []) -> URL {
        var c = URLComponents(); c.scheme = "desktophub"; c.host = "files"
        c.queryItems = [URLQueryItem(name: "action", value: action), URLQueryItem(name: "directory", value: directory), URLQueryItem(name: "token", value: token)] + paths.map { URLQueryItem(name: "path", value: $0) } + extra.map { URLQueryItem(name: $0.0, value: $0.1) }
        return c.url!
    }
    func testBlankContextCanCreateWithoutTurningDirectoryIntoSelection() {
        let r = FinderFileRequest.decode(url("new-file", extra: [("ext", "json")]), token: "capability")
        XCTAssertEqual(r?.action, .newFile); XCTAssertEqual(r?.fileExtension, "json")
        XCTAssertEqual(r?.selection, [])
        XCTAssertEqual(r?.directory.path, "/tmp/测试 目录")
        let actions = FinderFileAction.available(hasSelection: false, archive: true)
        XCTAssertTrue(actions.contains(.newFile)); XCTAssertTrue(actions.contains(.terminal))
        XCTAssertFalse(actions.contains(.moveTo)); XCTAssertFalse(actions.contains(.extractHere))
    }
    func testMultiplePathsRemainSeparateAndUnicodeSurvives() {
        let r = FinderFileRequest.decode(url("copy-to", paths: ["/tmp/a & b.txt", "/tmp/中文.txt"]), token: "capability")
        XCTAssertEqual(r?.selection.map(\.path), ["/tmp/a & b.txt", "/tmp/中文.txt"])
    }
    func testRejectsUntrustedAmbiguousAndInvalidRequests() {
        for invalid in [url("move-to"), url("new-file", directory: "relative", extra: [("ext", "txt")]), url("new-file", token: "old", extra: [("ext", "txt")]), url("delete", paths: ["/tmp/a"]), url("copy-to", paths: ["relative"]), url("extract-here", paths: ["/tmp/a.zip", "/tmp/b.zip"])] {
            XCTAssertNil(FinderFileRequest.decode(invalid, token: "capability"))
        }
        var duplicate = URLComponents(url: url("new-file", extra: [("ext", "txt")]), resolvingAgainstBaseURL: false)!
        duplicate.queryItems?.append(URLQueryItem(name: "action", value: "move-to"))
        XCTAssertNil(FinderFileRequest.decode(duplicate.url!, token: "capability"))
        XCTAssertNil(FinderFileRequest.decode(url("new-file", extra: [("ext", "txt")]), token: ""))
    }
    /// The extension process supplies the extension, so it must never be able to
    /// ask for a path fragment or an over-long suffix.
    func testNewFileExtensionIsTreatedAsUntrustedInput() {
        XCTAssertNil(FinderFileRequest.decode(url("new-file"), token: "capability"), "no extension at all")
        XCTAssertNil(FinderFileRequest.decode(url("new-file", extra: [("ext", "")]), token: "capability"))
        XCTAssertNil(FinderFileRequest.decode(url("new-file", extra: [("ext", "../evil")]), token: "capability"))
        XCTAssertNil(FinderFileRequest.decode(url("new-file", extra: [("ext", "a/b")]), token: "capability"))
        XCTAssertNil(FinderFileRequest.decode(url("new-file", extra: [("ext", String(repeating: "x", count: 17))]), token: "capability"))
        XCTAssertNil(FinderFileRequest.decode(url("new-file", extra: [("ext", "txt"), ("ext", "md")]), token: "capability"), "ambiguous extension")
        XCTAssertEqual(FinderFileRequest.decode(url("new-file", extra: [("ext", "TXT")]), token: "capability")?.fileExtension, "txt")
    }
    func testCompressIsAvailableWhateverIsSelected() {
        XCTAssertFalse(FinderFileAction.available(hasSelection: true, archive: false).contains(.extractHere))
        XCTAssertTrue(FinderFileAction.available(hasSelection: true, archive: true).contains(.extractTo))
        XCTAssertTrue(FinderFileAction.available(hasSelection: true, archive: false).contains(.moveTo))
        XCTAssertTrue(FinderFileAction.available(hasSelection: false, archive: false).contains(.compress))
        XCTAssertTrue(FinderFileAction.available(hasSelection: true, archive: false).contains(.compress))
        XCTAssertTrue(FinderFileAction.available(hasSelection: true, archive: true).contains(.compress), "an archive can still be compressed again")
    }
    func testEveryActionHasAMenuSymbolAndGroup() {
        for action in FinderFileAction.allCases {
            XCTAssertFalse(action.symbol.isEmpty, "\(action) needs an icon")
        }
        XCTAssertEqual(FinderFileAction.compress.group, FinderFileAction.extractHere.group + 1)
    }
}
