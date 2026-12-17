import Foundation
import CArchive
import Darwin

public struct ArchiveMember: Identifiable, Sendable {
    public let id: Int
    public let path: String
    public let size: Int64
    public let directory: Bool
    /// True for single-file compressed streams (gzip, bzip2, xz, lzma, zstd). They have no
    /// container: the archive holds exactly one unnamed member and extracts to a single file.
    public let singleFileStream: Bool
}

public enum ArchiveFailure: Error, LocalizedError {
    case invalid(String), cancelled
    public var errorDescription: String? {
        switch self {
        case .invalid(let reason): return reason
        case .cancelled: return "已取消解压 / Extraction cancelled"
        }
    }
}

public final class ArchiveCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    public init() {}
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
    public func cancel() { lock.lock(); value = true; lock.unlock() }
    public func check() throws { lock.lock(); let cancelled = value; lock.unlock(); if cancelled { throw ArchiveFailure.cancelled } }
}

/// Read-only archive parsing; writes only ordinary files into a private staging directory.
public enum ArchiveEngine {
    public static let byteLimit: Int64 = 20 * 1024 * 1024 * 1024
    public static let entryLimit = 100_000
    /// Stripped as a unit so `x.tar.gz` extracts into `x`, matching Finder's Archive Utility.
    private static let compoundSuffixes = ["tar.gz", "tar.bz2", "tar.xz", "tar.zst", "tar.lzma", "tar.z", "tgz", "tbz2", "txz", "tzst"]

    public static func relativePath(_ path: String) throws -> String {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: true)
        guard !normalized.hasPrefix("/"), !normalized.contains("\0"), !parts.contains(".."),
              !(parts.first?.contains(":") ?? false), normalized.utf8.count < 4096 else {
            throw ArchiveFailure.invalid("压缩包内有无效路径 / Unsafe archive path: \(path)")
        }
        return parts.filter { $0 != "." }.joined(separator: "/")
    }
    /// Folder name produced for containers, file name produced for single-file streams.
    public static func outputName(_ url: URL) -> String {
        let name = url.lastPathComponent, lower = name.lowercased()
        var stem = url.deletingPathExtension().lastPathComponent
        for suffix in compoundSuffixes where lower.hasSuffix("." + suffix) {
            stem = String(name.dropLast(suffix.count + 1)); break
        }
        return stem.isEmpty || stem == "." || stem == ".." ? "Archive" : stem
    }
    private static func reader(_ url: URL, password: String) throws -> OpaquePointer {
        guard let reader = archive_read_new() else { throw ArchiveFailure.invalid("无法创建解压器 / Cannot create archive reader") }
        archive_read_support_filter_all(reader)
        archive_read_support_format_zip(reader); archive_read_support_format_7zip(reader)
        archive_read_support_format_rar(reader); archive_read_support_format_rar5(reader)
        archive_read_support_format_tar(reader); archive_read_support_format_cpio(reader)
        archive_read_support_format_iso9660(reader); archive_read_support_format_xar(reader)
        archive_read_support_format_cab(reader); archive_read_support_format_lha(reader)
        archive_read_support_format_ar(reader); archive_read_support_format_warc(reader)
        archive_read_support_format_empty(reader); archive_read_support_format_raw(reader)
        if !password.isEmpty { password.withCString { _ = archive_read_add_passphrase(reader, $0) } }
        let status = url.path.withCString { archive_read_open_filename(reader, $0, 65536) }
        if status < 0 { let error = failure(reader); archive_read_free(reader); throw error }
        return reader
    }
    private static func failure(_ reader: OpaquePointer) -> ArchiveFailure {
        .invalid(archive_error_string(reader).map { String(cString: $0) } ?? "解压失败 / Archive read failed")
    }
    /// Valid only after a successful header read.
    private enum Shape { case container, stream, unrecognised }
    /// The raw format means "no container". A real single-file stream always has a compression
    /// filter in front of it, so anything else that lands here is not an archive at all —
    /// without this check a plain text file would be "extracted" as a one-file stream.
    private static func shape(_ reader: OpaquePointer) -> Shape {
        guard archive_format_name(reader).map({ String(cString: $0) }) == "raw" else { return .container }
        return archive_filter_code(reader, 0) == 0 ? .unrecognised : .stream
    }
    private static func streamMember(_ url: URL) throws -> ArchiveMember {
        ArchiveMember(id: 0, path: try relativePath(outputName(url)), size: 0, directory: false, singleFileStream: true)
    }
    private static func member(_ entry: OpaquePointer, index: Int) throws -> ArchiveMember {
        guard let name = archive_entry_pathname(entry) else { throw ArchiveFailure.invalid("无法读取文件名 / Missing filename") }
        let path = try relativePath(String(cString: name))
        let kind = archive_entry_filetype(entry) & mode_t(S_IFMT)
        guard archive_entry_symlink(entry) == nil, archive_entry_hardlink(entry) == nil,
              kind == mode_t(S_IFREG) || kind == mode_t(S_IFDIR) else {
            throw ArchiveFailure.invalid("暂不解压链接或特殊文件 / Links and special files are not supported: \(path)")
        }
        return ArchiveMember(id: index, path: path, size: max(0, archive_entry_size(entry)), directory: kind == mode_t(S_IFDIR), singleFileStream: false)
    }
    public static func list(_ url: URL, password: String = "", cancellation: ArchiveCancellation = .init()) throws -> [ArchiveMember] {
        let r = try reader(url, password: password); defer { archive_read_free(r) }
        var entries: [ArchiveMember] = [], entry: OpaquePointer?
        while true {
            try cancellation.check()
            let status = archive_read_next_header(r, &entry)
            if status == 1 { break }
            guard status == 0, let entry else { throw failure(r) }
            switch shape(r) {
            case .unrecognised: throw ArchiveFailure.invalid("无法识别的压缩包 / Unrecognised archive format")
            case .stream: return [try streamMember(url)]
            case .container: break
            }
            entries.append(try member(entry, index: entries.count))
            guard entries.count <= entryLimit else { throw ArchiveFailure.invalid("文件数量超过 \(entryLimit) / Too many entries") }
            guard archive_read_data_skip(r) >= 0 else { throw failure(r) }
        }
        return entries
    }
    /// Returns the published folder, or the restored file for a single-file compressed stream.
    public static func extract(_ url: URL, to destination: URL, password: String = "", cancellation: ArchiveCancellation = .init(), progress: @Sendable (Int, Int64) -> Void = { _, _ in }) throws -> URL {
        let fm = FileManager.default
        let stage = destination.appendingPathComponent(".desktophub-unpack-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let r = try reader(url, password: password); defer { archive_read_free(r) }
        var entry: OpaquePointer?, count = 0, written: Int64 = 0, streamPath: String?
        var buffer = [UInt8](repeating: 0, count: 65536)
        var lastUpdate = Date.distantPast
        while true {
            try cancellation.check()
            let status = archive_read_next_header(r, &entry)
            if status == 1 { break }
            guard status == 0, let entry else { throw failure(r) }
            let stream: Bool
            switch shape(r) {
            case .container: stream = false
            case .stream: stream = true
            case .unrecognised: throw ArchiveFailure.invalid("无法识别的压缩包 / Unrecognised archive format")
            }
            let item = stream ? try streamMember(url) : try member(entry, index: count)
            if stream { streamPath = item.path }
            count += 1
            guard count <= entryLimit, item.size <= byteLimit else { throw ArchiveFailure.invalid("压缩包超过解压限制 / Archive exceeds extraction limits") }
            if item.path.isEmpty { continue }
            let output = stage.appendingPathComponent(item.path, isDirectory: item.directory)
            guard output.standardizedFileURL.path.hasPrefix(stage.path + "/") else { throw ArchiveFailure.invalid("无效路径 / Invalid path") }
            if item.directory { try fm.createDirectory(at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]); continue }
            try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = output.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600) }
            guard fd >= 0 else { throw ArchiveFailure.invalid("无法写入或包内路径重复 / Cannot write or duplicate archive entry: \(item.path)") }
            do {
                while true {
                    try cancellation.check()
                    let n = archive_read_data(r, &buffer, buffer.count)
                    if n == 0 { break }
                    guard n > 0 else { throw failure(r) }
                    written += Int64(n)
                    guard written <= byteLimit else { throw ArchiveFailure.invalid("解压内容超过 20 GiB / Extracted data exceeds 20 GiB") }
                    try buffer.withUnsafeBytes { raw in
                        var offset = 0
                        while offset < n {
                            let result = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), n - offset)
                            if result < 0, errno == EINTR { continue }
                            guard result > 0 else { throw ArchiveFailure.invalid("无法写入文件 / File write failed") }
                            offset += result
                        }
                    }
                    if Date().timeIntervalSince(lastUpdate) > 0.08 { lastUpdate = Date(); progress(count, written) }
                }
                Darwin.close(fd)
            } catch { Darwin.close(fd); throw error }
        }
        try cancellation.check()
        let name = streamPath ?? outputName(url)
        var result = destination.appendingPathComponent(name, isDirectory: streamPath == nil), suffix = 2
        let published = streamPath == nil ? stage.path : stage.appendingPathComponent(name).path
        while true {
            try cancellation.check()
            if renamex_np(published, result.path, UInt32(RENAME_EXCL)) == 0 { break }
            guard errno == EEXIST || errno == ENOTEMPTY else { throw ArchiveFailure.invalid("无法保存解压结果 / Cannot publish extracted result (\(errno))") }
            let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            result = destination.appendingPathComponent(stem + " " + String(suffix) + (ext.isEmpty ? "" : "." + ext), isDirectory: streamPath == nil)
            suffix += 1
        }
        progress(count, written)
        return result
    }
}
