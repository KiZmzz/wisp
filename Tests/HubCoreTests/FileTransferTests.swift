import XCTest
@testable import HubCore

final class FileTransferTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("transfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func makeFile(_ name: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? root).appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    func testMovingKeepsBothFilesOnAClash() throws {
        let source = root.appendingPathComponent("from"); let destination = root.appendingPathComponent("to")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = try makeFile("报告.pdf", in: source)
        try makeFile("报告.pdf", in: destination)

        let outcome = FileTransfer.perform([file], into: destination, copy: false)
        XCTAssertEqual(outcome, .init(completed: 1, failures: []))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the original moved")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("报告 2.pdf").path))
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("报告.pdf")), "报告.pdf", "the existing file is untouched")
    }

    func testCopyingLeavesTheOriginalInPlace() throws {
        let destination = root.appendingPathComponent("to")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = try makeFile("notes.md")
        XCTAssertEqual(FileTransfer.perform([file], into: destination, copy: true).completed, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("notes.md").path))
    }

    func testAFolderCannotBeMovedInsideItself() throws {
        let folder = root.appendingPathComponent("outer")
        let inner = folder.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let outcome = FileTransfer.perform([folder], into: inner, copy: false)
        XCTAssertEqual(outcome.completed, 0)
        XCTAssertEqual(outcome.failures.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "the source is left alone")
    }

    func testAvailableURLWalksPastExistingNames() throws {
        let folder = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = try makeFile("a.txt")
        XCTAssertEqual(FileTransfer.availableURL(for: source, in: folder).lastPathComponent, "a.txt")
        try makeFile("a.txt", in: folder); try makeFile("a 2.txt", in: folder)
        XCTAssertEqual(FileTransfer.availableURL(for: source, in: folder).lastPathComponent, "a 3.txt")
        let noExtension = try makeFile("README")
        try makeFile("README", in: folder)
        XCTAssertEqual(FileTransfer.availableURL(for: noExtension, in: folder).lastPathComponent, "README 2")
    }

    func testAFileAlreadyInTheFolderIsNotRenamed() throws {
        let file = try makeFile("here.txt")
        XCTAssertEqual(FileTransfer.availableURL(for: file, in: root).lastPathComponent, "here.txt")
    }

    func testOneBadSourceDoesNotStopTheRest() throws {
        let destination = root.appendingPathComponent("to")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let good = try makeFile("good.txt")
        let missing = root.appendingPathComponent("missing.txt")
        let outcome = FileTransfer.perform([missing, good], into: destination, copy: true)
        XCTAssertEqual(outcome.completed, 1)
        XCTAssertEqual(outcome.failures.count, 1)
    }
}
