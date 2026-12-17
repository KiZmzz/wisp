import Foundation

/// Step index in Wisp's two-step setup assistant.
public enum OnboardingStep: Int, Codable, Equatable, CaseIterable, Sendable {
    case chooseModules = 0
    case permissions = 1
}

/// Draft persisted only while first-run onboarding is in progress (before completion).
/// Stored separately from `preferences.json` so quitting or restarting mid-setup resumes
/// cleanly without misclassifying the user as an existing completed install.
public struct OnboardingDraft: Codable, Equatable, Sendable {
    public var version: Int
    public var step: OnboardingStep
    public var enabled: Set<HubModule>
    public var language: String

    public init(
        version: Int = 1,
        step: OnboardingStep = .chooseModules,
        enabled: Set<HubModule> = OnboardingPermissionPlanner.recommendedModules,
        language: String = "zh-Hans"
    ) {
        self.version = version
        self.step = step
        self.enabled = enabled
        self.language = language == "en" ? "en" : "zh-Hans"
    }

    public var english: Bool { language == "en" }

    private enum CodingKeys: String, CodingKey {
        case version, step, enabled, language
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        step = (try? c.decodeIfPresent(OnboardingStep.self, forKey: .step)) ?? .chooseModules
        enabled = (try? c.decodeIfPresent(Set<HubModule>.self, forKey: .enabled)) ?? OnboardingPermissionPlanner.recommendedModules
        let rawLang = (try? c.decodeIfPresent(String.self, forKey: .language)) ?? "zh-Hans"
        language = rawLang == "en" ? "en" : "zh-Hans"
    }
}

/// Explicit protection errors surfaced whenever preference or draft persistence cannot
/// proceed safely without risking user data loss.
public enum PreferencesProtectionError: LocalizedError, Equatable, Sendable {
    case unreadableExistingPreferences(String)
    case draftPersistenceFailed(String)

    public func message(english: Bool) -> String {
        switch self {
        case .unreadableExistingPreferences(let reason):
            return english
                ? "Existing preferences.json could not be read and is protected from being overwritten (\(reason)). Back up or repair it in Finder before saving new settings."
                : "原有配置文件 preferences.json 无法读取，已禁止覆盖以保护原数据（\(reason)）。请先在访达中检查或选择备份后恢复。"
        case .draftPersistenceFailed(let reason):
            return english
                ? "Could not save setup progress (\(reason)). Your latest choices are kept in memory; please retry before restarting."
                : "无法保存当前配置进度（\(reason)）。你的选择仍在当前窗口中，请重试保存后再重启。"
        }
    }

    public var errorDescription: String? {
        message(english: false)
    }
}

/// Separate draft persisted only during a Settings-initiated re-run of the setup assistant
/// (e.g. when restarting Wisp for a permission toggle), never touching `preferences.json`.
public struct OnboardingRerunDraft: Codable, Equatable, Sendable {
    public var version: Int
    public var step: OnboardingStep
    public var enabled: Set<HubModule>
    public var language: String
    public var initialEnabled: Set<HubModule>
    public var initialLanguage: String
    public var savedAt: Date

    public init(
        version: Int = 1,
        step: OnboardingStep = .chooseModules,
        enabled: Set<HubModule>,
        language: String,
        initialEnabled: Set<HubModule>,
        initialLanguage: String,
        savedAt: Date = Date()
    ) {
        self.version = version
        self.step = step
        self.enabled = enabled
        self.language = language == "en" ? "en" : "zh-Hans"
        self.initialEnabled = initialEnabled
        self.initialLanguage = initialLanguage == "en" ? "en" : "zh-Hans"
        self.savedAt = savedAt
    }

    public var onboardingDraft: OnboardingDraft {
        OnboardingDraft(step: step, enabled: enabled, language: language)
    }

    public func isExpired(referenceDate: Date = Date(), maxAge: TimeInterval = 30 * 60) -> Bool {
        let elapsed = referenceDate.timeIntervalSince(savedAt)
        return elapsed > maxAge || elapsed < -300
    }
}

/// Deterministic launch classification distinguishing fresh installs, in-progress resumes,
/// upgrading DesktopHub/Wisp users, and corrupted/unreadable existing preferences.
public enum OnboardingLaunchDecision: Equatable, Sendable {
    case freshInstall(OnboardingDraft)
    case resumeDraft(OnboardingDraft)
    case existingUser(HubPreferences)
    case unreadablePreferences(String)

    public var requiresFirstRunOnboarding: Bool {
        switch self {
        case .freshInstall, .resumeDraft: return true
        case .existingUser, .unreadablePreferences: return false
        }
    }

    public var initialDraft: OnboardingDraft? {
        switch self {
        case .freshInstall(let draft), .resumeDraft(let draft): return draft
        case .existingUser, .unreadablePreferences: return nil
        }
    }
}

/// Pure file-backed detection, draft persistence, and commit merge logic for onboarding.
public enum OnboardingStorage {
    public static let preferencesFileName = "preferences.json"
    public static let draftFileName = "onboarding-draft.json"
    public static let rerunDraftFileName = "onboarding-rerun-draft.json"
    public static let defaultRerunDraftMaxAge: TimeInterval = 30 * 60

    private static let legacyFiles: [String] = [
        "launchpad.json",
        "usage.json",
        "extra-apps.json",
        "application-index.json",
        "shelf.json",
        "workbenches.json",
        RecoveryRecordFiles.workbench,
        RecoveryRecordFiles.focusMode,
        "system-dock-original.json"
    ]

    private static let legacyContentDirs: [String] = [
        "Captures",
        "Recordings",
        "Shelf",
        "Launcher Backups"
    ]

    public static func preferencesURL(in directory: URL) -> URL {
        directory.appendingPathComponent(preferencesFileName)
    }

    public static func draftURL(in directory: URL) -> URL {
        directory.appendingPathComponent(draftFileName)
    }

    public static func rerunDraftURL(in directory: URL) -> URL {
        directory.appendingPathComponent(rerunDraftFileName)
    }

    /// Inspects `directory` without creating or mutating any files.
    public static func detectLaunch(in directory: URL, fileManager: FileManager = .default) -> OnboardingLaunchDecision {
        let prefsURL = preferencesURL(in: directory)

        if fileManager.fileExists(atPath: prefsURL.path) {
            do {
                let data = try Data(contentsOf: prefsURL)
                let decoded = try JSONDecoder().decode(HubPreferences.self, from: data)
                if !decoded.onboardingCompleted {
                    if let draft = loadDraft(in: directory, fileManager: fileManager) {
                        return .resumeDraft(draft)
                    }
                    return .resumeDraft(OnboardingDraft(
                        step: .chooseModules,
                        enabled: decoded.enabled,
                        language: decoded.language
                    ))
                }
                return .existingUser(decoded)
            } catch {
                // Never treat a corrupt or unreadable existing preferences file as a fresh
                // install, and never overwrite it automatically.
                return .unreadablePreferences(error.localizedDescription)
            }
        }

        if let draft = loadDraft(in: directory, fileManager: fileManager) {
            return .resumeDraft(draft)
        }

        if hasLegacyUserArtifacts(in: directory, fileManager: fileManager) {
            var migrated = HubPreferences()
            migrated.onboardingCompleted = true
            return .existingUser(migrated)
        }

        return .freshInstall(OnboardingDraft())
    }

    public static func hasLegacyUserArtifacts(in directory: URL, fileManager: FileManager = .default) -> Bool {
        for name in legacyFiles {
            if fileManager.fileExists(atPath: directory.appendingPathComponent(name).path) {
                return true
            }
        }
        for name in legacyContentDirs {
            let dirURL = directory.appendingPathComponent(name, isDirectory: true)
            guard let items = try? fileManager.contentsOfDirectory(atPath: dirURL.path) else { continue }
            if items.contains(where: { !$0.hasPrefix(".") }) {
                return true
            }
        }
        return false
    }

    public static func loadDraft(in directory: URL, fileManager: FileManager = .default) -> OnboardingDraft? {
        let url = draftURL(in: directory)
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let draft = try? JSONDecoder().decode(OnboardingDraft.self, from: data) else {
            return nil
        }
        return draft
    }

    public static func saveDraft(
        _ draft: OnboardingDraft,
        in directory: URL,
        fileManager: FileManager = .default,
        writer: ((Data, URL) throws -> Void)? = nil
    ) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(draft)
        let target = draftURL(in: directory)
        if let writer {
            try writer(data, target)
        } else {
            try data.write(to: target, options: .atomic)
        }
    }

    public static func clearDraft(in directory: URL, fileManager: FileManager = .default) {
        let url = draftURL(in: directory)
        if fileManager.fileExists(atPath: url.path) {
            try? fileManager.removeItem(at: url)
        }
    }

    public static func loadRerunDraft(
        in directory: URL,
        referenceDate: Date = Date(),
        maxAge: TimeInterval = defaultRerunDraftMaxAge,
        fileManager: FileManager = .default
    ) -> OnboardingRerunDraft? {
        let url = rerunDraftURL(in: directory)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let draft = try? JSONDecoder().decode(OnboardingRerunDraft.self, from: data) else {
            // Corrupt rerun draft cannot resume reliably; discard only the throwaway rerun draft.
            try? fileManager.removeItem(at: url)
            return nil
        }
        if draft.isExpired(referenceDate: referenceDate, maxAge: maxAge) {
            try? fileManager.removeItem(at: url)
            return nil
        }
        return draft
    }

    public static func saveRerunDraft(
        _ draft: OnboardingRerunDraft,
        in directory: URL,
        fileManager: FileManager = .default,
        writer: ((Data, URL) throws -> Void)? = nil
    ) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(draft)
        let target = rerunDraftURL(in: directory)
        if let writer {
            try writer(data, target)
        } else {
            try data.write(to: target, options: .atomic)
        }
    }

    public static func clearRerunDraft(in directory: URL, fileManager: FileManager = .default) {
        let url = rerunDraftURL(in: directory)
        if fileManager.fileExists(atPath: url.path) {
            try? fileManager.removeItem(at: url)
        }
    }

    /// Creates a verified timestamped backup copy of an unreadable `preferences.json`
    /// without deleting the original file until the caller writes a verified replacement.
    public static func backupCorruptedPreferences(
        in directory: URL,
        date: Date = Date(),
        fileManager: FileManager = .default
    ) throws -> URL {
        let source = preferencesURL(in: directory)
        let originalBytes = try Data(contentsOf: source)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        var candidate = directory.appendingPathComponent("preferences.corrupted-\(stamp).json")
        var suffix = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("preferences.corrupted-\(stamp)-\(suffix).json")
            suffix += 1
        }
        try originalBytes.write(to: candidate, options: .atomic)
        // Verify backup integrity before returning.
        let verified = try Data(contentsOf: candidate)
        guard verified == originalBytes else {
            throw CocoaError(.fileWriteUnknown)
        }
        return candidate
    }

    /// Produces the committed preferences for a first-run onboarding completion.
    /// Explicitly keeps `hidesSystemDock = false` so system settings are never altered silently.
    public static func mergedFirstRun(
        draft: OnboardingDraft,
        base: HubPreferences = HubPreferences()
    ) -> HubPreferences {
        var result = base
        result.enabled = draft.enabled
        result.language = draft.language == "en" ? "en" : "zh-Hans"
        result.hidesSystemDock = false
        result.onboardingCompleted = true
        return result
    }

    /// Merges a re-run onboarding draft into the latest live preferences using only the
    /// fields that changed relative to the snapshot captured when re-run started, so
    /// concurrent edits to shortcuts, appearance, or other settings are preserved.
    public static func mergedRerun(
        draft: OnboardingDraft,
        initialEnabled: Set<HubModule>,
        initialLanguage: String,
        latest: HubPreferences
    ) -> HubPreferences {
        var result = latest
        let added = draft.enabled.subtracting(initialEnabled)
        let removed = initialEnabled.subtracting(draft.enabled)
        result.enabled.formUnion(added)
        result.enabled.subtract(removed)
        let normalizedDraftLang = draft.language == "en" ? "en" : "zh-Hans"
        if normalizedDraftLang != initialLanguage {
            result.language = normalizedDraftLang
        }
        result.onboardingCompleted = true
        return result
    }

    /// Three-way field-level merge for preferences edited concurrently while an onboarding
    /// commit was in flight. Any field untouched by the onboarding commit retains live user
    /// edits made after `base`; any field modified by onboarding is preserved unless the user
    /// explicitly mutated that same field after commit began. `enabled` merges module additions
    /// and removals as sets, and `onboardingCompleted` always stays `true`.
    public static func mergedConcurrentPreferences(
        base: HubPreferences,
        committed: HubPreferences,
        latest: HubPreferences
    ) -> HubPreferences {
        var resultCommitted = committed
        resultCommitted.onboardingCompleted = true
        guard latest != base else { return resultCommitted }

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        guard let baseData = try? encoder.encode(base),
              let committedData = try? encoder.encode(resultCommitted),
              let latestData = try? encoder.encode(latest),
              let baseMap = try? decoder.decode([String: OnboardingJSONValue].self, from: baseData),
              let committedMap = try? decoder.decode([String: OnboardingJSONValue].self, from: committedData),
              let latestMap = try? decoder.decode([String: OnboardingJSONValue].self, from: latestData) else {
            return resultCommitted
        }

        var mergedMap: [String: OnboardingJSONValue] = [:]
        let allKeys = Set(baseMap.keys).union(committedMap.keys).union(latestMap.keys)
        for key in allKeys {
            if key == "onboardingCompleted" {
                mergedMap[key] = .bool(true)
            } else if latestMap[key] != baseMap[key] {
                if let liveValue = latestMap[key] {
                    mergedMap[key] = liveValue
                }
            } else if let committedValue = committedMap[key] {
                mergedMap[key] = committedValue
            }
        }

        guard let mergedData = try? encoder.encode(mergedMap),
              var decoded = try? decoder.decode(HubPreferences.self, from: mergedData) else {
            return resultCommitted
        }

        // Preserve concurrent module toggles alongside onboarding module changes.
        let onboardingAdded = resultCommitted.enabled.subtracting(base.enabled)
        let onboardingRemoved = base.enabled.subtracting(resultCommitted.enabled)
        let liveAdded = latest.enabled.subtracting(base.enabled)
        let liveRemoved = base.enabled.subtracting(latest.enabled)
        var mergedEnabled = base.enabled
        mergedEnabled.formUnion(onboardingAdded)
        mergedEnabled.subtract(onboardingRemoved)
        mergedEnabled.formUnion(liveAdded)
        mergedEnabled.subtract(liveRemoved)
        decoded.enabled = mergedEnabled
        decoded.onboardingCompleted = true
        return decoded
    }
}

/// Lossless JSON AST used for exact type-preserving three-way preference merging
/// without `JSONSerialization` `NSNumber`/Bool ambiguity.
private enum OnboardingJSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([OnboardingJSONValue])
    case object([String: OnboardingJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([OnboardingJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: OnboardingJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
