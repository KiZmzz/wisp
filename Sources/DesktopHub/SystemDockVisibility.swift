import AppKit

/// Only two Dock keys belong to this feature. Never replace its entire domain:
/// pinned apps, size, placement and other tools' settings must survive.
struct SystemDockSettings: Codable, Equatable {
    var autohide: Bool?
    var delay: Double?
    static let hidden = Self(autohide: true, delay: 86_400)
}

// All mutable state is confined to HubCoordinator.systemDockQueue.
final class SystemDockVisibility: @unchecked Sendable {
    private let backupURL: URL
    private let read: () -> SystemDockSettings
    private let write: (SystemDockSettings) throws -> Void
    private let reload: () throws -> Void
    private var applied: Bool?

    init(backupURL: URL, read: @escaping () -> SystemDockSettings = SystemDockVisibility.readSettings,
         write: @escaping (SystemDockSettings) throws -> Void = SystemDockVisibility.writeSettings,
         reload: @escaping () throws -> Void = SystemDockVisibility.reloadDock) {
        self.backupURL = backupURL; self.read = read; self.write = write; self.reload = reload
    }

    /// Called exclusively on the coordinator's serial utility queue.
    func setHidden(_ hidden: Bool) throws {
        guard applied != hidden else { return }
        applied = nil // A failed write/reload must still allow a later restore.
        if hidden {
            // Keep an existing backup after a crash; it contains the user's
            // originals, whereas the current Dock already has our overrides.
            if !FileManager.default.fileExists(atPath: backupURL.path) {
                try FileManager.default.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(read()).write(to: backupURL, options: .atomic)
            } else {
                _ = try JSONDecoder().decode(SystemDockSettings.self, from: Data(contentsOf: backupURL))
            }
            if read() != .hidden { try write(.hidden); try reload() }
        } else if FileManager.default.fileExists(atPath: backupURL.path) {
            let original = try JSONDecoder().decode(SystemDockSettings.self, from: Data(contentsOf: backupURL))
            let current = read()
            var restored = current
            // Respect changes the user made in System Settings while running.
            if current.autohide == SystemDockSettings.hidden.autohide { restored.autohide = original.autohide }
            if current.delay == SystemDockSettings.hidden.delay { restored.delay = original.delay }
            if restored != current { try write(restored); try reload() }
            try FileManager.default.removeItem(at: backupURL)
        }
        applied = hidden
    }

    private static let domain = "com.apple.dock" as CFString
    static func readSettings() -> SystemDockSettings {
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return SystemDockSettings(
            autohide: (CFPreferencesCopyValue("autohide" as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? NSNumber)?.boolValue,
            delay: (CFPreferencesCopyValue("autohide-delay" as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? NSNumber)?.doubleValue)
    }
    static func writeSettings(_ value: SystemDockSettings) throws {
        CFPreferencesSetValue("autohide" as CFString, value.autohide.map { NSNumber(value: $0) }, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSetValue("autohide-delay" as CFString, value.delay.map { NSNumber(value: $0) }, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
    static func reloadDock() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["-u", NSUserName(), "Dock"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        // Exit 1 also means Dock was not running; it will read the new keys on launch.
        guard process.terminationStatus == 0 || process.terminationStatus == 1 else { throw CocoaError(.executableRuntimeMismatch) }
    }
}
