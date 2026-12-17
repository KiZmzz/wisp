import XCTest
@testable import HubCore

final class ZipCompressorTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DesktopHubZIP-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    func testMultipleFilesWithChineseSpacesAndOptionLikeNamesRoundTrip() throws {
        let dir = try root(), a = dir.appendingPathComponent("中文 & 文档.txt"), b = dir.appendingPathComponent("-option.txt")
        try Data("你好".utf8).write(to: a); try Data("keep".utf8).write(to: b)
        let zip = dir.appendingPathComponent("result.zip")
        try ZipCompressor.create(sources: [a, b], destination: zip)
        let out = try ArchiveEngine.extract(zip, to: dir)
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent(a.lastPathComponent), encoding: .utf8), "你好")
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent(b.lastPathComponent), encoding: .utf8), "keep")
    }
    func testSingleChineseFileHasPortableUTF8HeaderWithoutParentWrapper() throws {
        let dir = try root(), input = dir.appendingPathComponent("性能测试.json"), zip = dir.appendingPathComponent("test.zip")
        try Data("{}\n".utf8).write(to: input)
        try ZipCompressor.create(sources: [input], destination: zip)
        XCTAssertEqual(try ArchiveEngine.list(zip).map(\.path), [input.lastPathComponent])
        let data = try Data(contentsOf: zip)
        XCTAssertNotEqual(data[7] & 0x08, 0, "ZIP UTF-8 filename flag must be set")
    }
    func testFolderKeepsParentAndNeverOverwritesOrArchivesItself() throws {
        let dir = try root(), folder = dir.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: folder.appendingPathComponent("file.txt"))
        let zip = dir.appendingPathComponent("folder.zip")
        try ZipCompressor.create(sources: [folder], destination: zip)
        XCTAssertTrue(try ArchiveEngine.list(zip).contains { $0.path == "Folder/file.txt" })
        let original = try Data(contentsOf: zip)
        XCTAssertThrowsError(try ZipCompressor.create(sources: [folder], destination: zip))
        XCTAssertEqual(try Data(contentsOf: zip), original)
        XCTAssertThrowsError(try ZipCompressor.create(sources: [folder], destination: folder.appendingPathComponent("recursive.zip")))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasPrefix(".desktophub-pack-") })
    }
}
