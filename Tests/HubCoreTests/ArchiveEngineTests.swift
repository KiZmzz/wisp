import XCTest
@testable import HubCore

final class ArchiveEngineTests: XCTestCase {
    private func fixture(_ name: String) -> URL { Bundle.module.resourceURL!.appendingPathComponent("Fixtures/" + name) }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DesktopHubTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func testPreviewAndExtractChinesePathsAndEmptyDirectories() throws {
        let source = fixture("normal.zip"), root = try directory()
        let members = try ArchiveEngine.list(source)
        XCTAssertTrue(members.contains { $0.path == "中文目录/你好.txt" })
        let output = try ArchiveEngine.extract(source, to: root)
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("中文目录/你好.txt"), encoding: .utf8), "你好，世界\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("empty").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["normal"])
    }
    func testConflictsKeepExistingFolderAndPublishUniqueSibling() throws {
        let root = try directory(), source = fixture("normal.zip")
        let first = try ArchiveEngine.extract(source, to: root)
        try Data("keep".utf8).write(to: first.appendingPathComponent("sentinel"))
        let second = try ArchiveEngine.extract(source, to: root)
        XCTAssertEqual(second.lastPathComponent, "normal 2")
        XCTAssertEqual(try String(contentsOf: first.appendingPathComponent("sentinel"), encoding: .utf8), "keep")
    }
    func testUnsafeLinksPathsDuplicatesAndCorruptionLeaveNoPublishedOrPartialFiles() throws {
        for name in ["traversal.zip", "absolute.zip", "symlink.zip", "duplicate.zip", "corrupt.zip"] {
            let root = try directory()
            XCTAssertThrowsError(try ArchiveEngine.extract(fixture(name), to: root), name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [], name)
        }
    }
    func testPasswordFailureCleansStageAndCorrectPasswordExtracts() throws {
        let root = try directory(), source = fixture("encrypted.zip")
        XCTAssertThrowsError(try ArchiveEngine.extract(source, to: root, password: "wrong"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let output = try ArchiveEngine.extract(source, to: root, password: "test-password")
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("secret.txt"), encoding: .utf8), "test secret")
    }
    func testCancelledExtractionCleansStage() throws {
        let root = try directory(), token = ArchiveCancellation()
        token.cancel()
        XCTAssertThrowsError(try ArchiveEngine.extract(fixture("normal.zip"), to: root, cancellation: token))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
    func testTarGzipExtraction() throws {
        let output = try ArchiveEngine.extract(fixture("normal.tar.gz"), to: directory())
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("hello.txt"), encoding: .utf8), "hello tar")
        XCTAssertEqual(output.lastPathComponent, "normal")
    }
    func testAdditionalContainerFormatsExtract() throws {
        for name in ["normal.tar.bz2", "normal.tar.xz", "normal.tar.zst"] {
            let output = try ArchiveEngine.extract(fixture(name), to: directory())
            XCTAssertEqual(output.lastPathComponent, "normal", name)
            XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("hello.txt"), encoding: .utf8), "hello tar", name)
        }
        let cpio = try ArchiveEngine.extract(fixture("normal.cpio"), to: directory())
        XCTAssertEqual(try String(contentsOf: cpio.appendingPathComponent("hello.txt"), encoding: .utf8), "hello cpio")
    }
    func testSingleFileStreamsRestoreTheInnerFile() throws {
        for name in ["stream.txt.gz", "stream.txt.xz"] {
            let root = try directory(), source = fixture(name)
            let members = try ArchiveEngine.list(source)
            XCTAssertEqual(members.map(\.path), ["stream.txt"], name)
            XCTAssertEqual(members.first?.singleFileStream, true, name)
            let output = try ArchiveEngine.extract(source, to: root)
            XCTAssertEqual(output.lastPathComponent, "stream.txt", name)
            XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "hello stream\n", name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["stream.txt"], name)
        }
    }
    func testSingleFileStreamKeepsBothOnConflict() throws {
        let root = try directory(), source = fixture("stream.txt.gz")
        let first = try ArchiveEngine.extract(source, to: root)
        let second = try ArchiveEngine.extract(source, to: root)
        XCTAssertEqual(first.lastPathComponent, "stream.txt")
        XCTAssertEqual(second.lastPathComponent, "stream 2.txt")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["stream 2.txt", "stream.txt"])
    }
    func testPathValidationHandlesRootAndRejectsWindowsTraversal() throws {
        XCTAssertEqual(try ArchiveEngine.relativePath("./"), "")
        XCTAssertThrowsError(try ArchiveEngine.relativePath("C:\\escape.txt"))
        XCTAssertThrowsError(try ArchiveEngine.relativePath("dir\\..\\escape.txt"))
    }
}
