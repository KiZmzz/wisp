import Foundation

/// Development switches, read from the environment **or** from a small JSON file in the
/// app's support folder.
///
/// The file exists because macOS attributes privacy grants to the process that launched
/// the app: a build started straight from a shell gets no Accessibility or Screen
/// Recording access, which makes the window and preview paths untestable. Launching
/// through LaunchServices (`open -a`) keeps the real grants, but cannot pass environment
/// variables, so the switches have to be readable from disk.
enum BenchConfig {
    static let file = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DesktopHub/bench.json")

    private static let cached: [String: String] = {
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        // One-shot: a stale file must never put a normal launch into benchmark mode.
        try? FileManager.default.removeItem(at: file)
        return object
    }()

    static func value(_ key: String) -> String? {
        ProcessInfo.processInfo.environment[key] ?? cached[key]
    }
    static func number(_ key: String) -> Double? { value(key).flatMap(Double.init) }
    /// Empty string and missing are the same thing: off.
    static func flag(_ key: String) -> String? {
        guard let raw = value(key), !raw.isEmpty else { return nil }
        return raw
    }

    /// Runs the whole app against a throwaway support folder.
    ///
    /// The recovery acceptance needs to write, fail to write, crash and relaunch without
    /// touching the person's own workbenches, preferences or recovery records. A separate
    /// directory is the only way to do that honestly: copying the files back afterwards
    /// would still have modified them in between.
    static var dataDirectory: URL? {
        let raw = flag("DESKTOPHUB_DATA_DIR")
            ?? (Bundle.main.infoDictionary?["WispIsolatedDataDirectory"] as? String)
        guard let raw, !raw.isEmpty else { return nil }
        return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
    }
    /// Limits focus mode to the named bundles so an automated run never hides a real app.
    static var focusScope: Set<String>? {
        guard let raw = flag("DESKTOPHUB_FOCUS_SCOPE") else { return nil }
        let values = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return values.isEmpty ? nil : Set(values)
    }
    /// Makes the named recovery files fail to write, for the "record first" tests.
    static var blockedRecoveryWrites: Set<String> {
        guard let raw = flag("DESKTOPHUB_FAIL_RECOVERY_WRITE") else { return [] }
        return Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }
}
