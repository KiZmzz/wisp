import Foundation
import Darwin

public enum ZipCompressor {
    /// Run native ZIP tools off the UI thread; publish only a complete archive, without replacement.
    public static func create(sources: [URL], destination: URL) throws {
        let fm = FileManager.default
        guard !sources.isEmpty, sources.count <= 500, sources.allSatisfy({ $0.isFileURL && fm.fileExists(atPath: $0.path) }), destination.isFileURL else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let parent = sources[0].deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard sources.allSatisfy({ $0.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == parent }) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let outputParent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        for source in sources where (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let input = source.resolvingSymlinksInPath().standardizedFileURL.path
            let prefix = input.hasSuffix("/") ? input : input + "/"
            guard outputParent.path != input, !outputParent.path.hasPrefix(prefix) else { throw CocoaError(.fileWriteInvalidFileName) }
        }
        let temporary = outputParent.appendingPathComponent(".desktophub-pack-\(UUID().uuidString).zip")
        defer { try? fm.removeItem(at: temporary) }
        let process = Process(); process.standardOutput = FileHandle.nullDevice
        process.qualityOfService = .utility
        let errors = Pipe(); process.standardError = errors
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar"); process.currentDirectoryURL = parent
        // bsdtar uses the system libarchive ZIP writer, including explicit UTF-8 headers.
        // Apple's old Info-ZIP build lacks Unicode support despite listing it in help.
        process.arguments = ["--format", "zip", "--options", "zip:hdrcharset=UTF-8", "-cf", temporary.path, "--"] + sources.map(\.lastPathComponent)
        try process.run()
        // Drain stderr while the child runs, so a full pipe cannot deadlock a large archive.
        let errorData = errors.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "DesktopHub.Zip", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(data: errorData.prefix(4096), encoding: .utf8) ?? "ZIP failed"])
        }
        guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
}
