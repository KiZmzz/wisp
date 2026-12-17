import Foundation
import OSLog

/// Canonical filenames for crash-recovery records shared across HubCore launch detection,
/// HubCoordinator bootstrap, WorkbenchService, and FocusModeEngine.
public enum RecoveryRecordFiles {
    public static let workbench = "workbench-state.json"
    public static let focusMode = "focus-mode.json"
}

/// Small, explicit persistence layer for the recovery records.
///
/// The previous code caught write errors and logged them, and every caller carried on as
/// if the record existed. For a feature whose whole point is "this can be undone", that
/// is the difference between a recoverable change and a lost desktop: the record has to
/// exist *before* the change, and its absence has to stop the operation.
///
/// Writes are atomic (a crash cannot leave half a JSON file), the parent directory is
/// created on demand, and every failure is returned to the caller.
public enum RecoveryStore {
    public enum Failure: Error, LocalizedError, Equatable {
        case encode(String)
        case write(String)

        public var errorDescription: String? {
            switch self {
            case .encode(let detail): return "Could not encode the recovery record: \(detail)"
            case .write(let detail): return "Could not write the recovery record: \(detail)"
            }
        }
    }

    /// What was on disk.
    ///
    /// A file that exists but cannot be decoded is *not* an empty file. Deleting it would
    /// throw away the only description of where the windows were, so the distinction is
    /// part of the API rather than something each caller guesses from an optional.
    public enum Load<Value> {
        case absent
        case stored(Value)
        case corrupt(String)
    }

    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        // Acceptance hook: a read-only volume is the honest way to test this, but it also
        // needs a second disk image and an unmount. The hook fails exactly one named file
        // so the caller's failure path runs without touching the rest of the data
        // directory. It is empty in every normal launch.
        if RecoveryFaultInjection.shared.isBlocked(url) {
            throw Failure.write("blocked by the acceptance fault injection")
        }
        let data: Data
        do { data = try JSONEncoder().encode(value) }
        catch { throw Failure.encode(error.localizedDescription) }
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            catch { throw Failure.write(error.localizedDescription) }
        }
        do { try data.write(to: url, options: .atomic) }
        catch { throw Failure.write(error.localizedDescription) }
    }

    public static func load<T: Decodable>(_ type: T.Type, from url: URL) -> Load<T> {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        do {
            let data = try Data(contentsOf: url)
            return .stored(try JSONDecoder().decode(type, from: data))
        } catch {
            logger.error("recovery record \(url.lastPathComponent) is unreadable: \(error.localizedDescription)")
            return .corrupt(error.localizedDescription)
        }
    }

    public static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        if case .stored(let value) = load(type, from: url) { return value }
        return nil
    }

    public static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Intentionally keeps a file it could not decode: the record is the only description
    /// of where the windows were, and a decode failure may be a version mismatch that a
    /// later build can still read.
    public static func quarantine(_ url: URL) {
        let aside = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".unreadable")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
    }

    private static let logger = Logger(subsystem: "dev.local.DesktopHub", category: "RecoveryStore")
}

/// Acceptance-only fault injection for the recovery writes.
///
/// Configured once at launch from the bench switches; empty in every normal launch, so
/// `isBlocked` is a set lookup on an empty set.
public final class RecoveryFaultInjection: @unchecked Sendable {
    public static let shared = RecoveryFaultInjection()
    private let lock = NSLock()
    private var blocked: Set<String> = []
    /// File name → how many writes may still succeed. Lets a test fail the *second* write
    /// of a two-phase record (the outcome) without failing the first (the conservative one).
    private var allowed: [String: Int] = [:]
    private var attempts: [String: Int] = [:]

    /// Names are file names, e.g. `workbench-state.json`, so one run can fail the
    /// workbench record and leave the focus record writable.
    public func block(_ names: Set<String>) {
        lock.lock(); blocked = names; allowed = [:]; attempts = [:]; lock.unlock()
    }
    /// Fails every write to `name` after `count` successful ones.
    public func blockAfter(_ name: String, count: Int) {
        lock.lock(); blocked = []; attempts = [:]; allowed = [name: count]; lock.unlock()
    }
    public func isBlocked(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let name = url.lastPathComponent
        if blocked.contains(name) { return true }
        guard let remaining = allowed[name] else { return false }
        let seen = attempts[name] ?? 0
        attempts[name] = seen + 1
        return seen >= remaining
    }
    public var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return blocked.isEmpty && allowed.isEmpty }
}
