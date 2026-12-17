import Foundation
import OSLog

/// Opt-in measurement sink.
///
/// Nothing is recorded unless `DESKTOPHUB_BENCH_FILE` names a path we can write. That
/// keeps the shipping build free of both the file handle and the formatting cost, and
/// makes every number in the report reproducible with one environment variable.
enum PerfLog {
    static let path: String? = BenchConfig.value("DESKTOPHUB_BENCH_FILE")
    static var enabled: Bool { path != nil }
    private static let queue = DispatchQueue(label: "dev.local.DesktopHub.perf", qos: .utility)
    private static let log = Logger(subsystem: "dev.local.DesktopHub", category: "Perf")

    /// Wall-clock mark, in the same format as the app's os_log output so the two can be
    /// cross-read: `<unix seconds> <name> <detail>`.
    static func mark(_ name: String, _ detail: String = "") {
        guard let path else { return }
        log.notice("perf \(name, privacy: .public) \(detail, privacy: .public)")
        let line = String(format: "%.3f %@ %@\n", Date().timeIntervalSince1970, name, detail)
        queue.async { append(line, to: path) }
    }

    /// Synchronous variant for termination paths. The async queue may never get a turn
    /// after `applicationWillTerminate` returns, and a quit measurement that vanishes with
    /// the process cannot be compared with anything.
    ///
    /// It still goes through the same serial queue: two file handles that both seek to the
    /// end and then write can overwrite each other, which is exactly how a quit mark went
    /// missing in the baseline run.
    static func markSync(_ name: String, _ detail: String = "") {
        guard let path else { return }
        log.notice("perf \(name, privacy: .public) \(detail, privacy: .public)")
        let line = String(format: "%.3f %@ %@\n", Date().timeIntervalSince1970, name, detail)
        queue.sync { append(line, to: path) }
    }

    private static func append(_ line: String, to path: String) {
        guard let data = line.data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile(); handle.write(data); try? handle.close()
        } else {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    /// Convenience for "how long did this block take", in milliseconds.
    static func since(_ start: CFAbsoluteTime, _ name: String, _ detail: String = "") {
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        mark(name, String(format: "ms=%.2f", ms) + (detail.isEmpty ? "" : " " + detail))
    }

    static func begin(_ name: String) -> CFAbsoluteTime {
        let start = CFAbsoluteTimeGetCurrent()
        mark(name + ".begin")
        return start
    }
}
