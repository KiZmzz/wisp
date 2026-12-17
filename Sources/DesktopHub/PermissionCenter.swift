import AppKit
import ApplicationServices
import AVFoundation
import Combine
import HubCore
import FinderSync

/// Result returned by an individual system permission prober.
enum PermissionProbeOutcome: Equatable, Sendable {
    case granted
    case notGranted
    case denied
    case restricted
    case needsRestart
    case probeError(String)

    var status: OnboardingPermissionStatus {
        switch self {
        case .granted: return .granted
        case .notGranted: return .notGranted
        case .denied: return .denied
        case .restricted: return .restricted
        case .needsRestart: return .needsRestart
        case .probeError(let detail): return .probeError(detail)
        }
    }
}

/// Low-level per-permission probing abstraction so production runs real macOS APIs
/// strictly on demand, and automated tests can inject spies to assert exact probe counts,
/// concurrency coalescing, cancellation, generation filtering, and error states.
protocol PermissionProbing: Sendable {
    func probeAccessibility() -> PermissionProbeOutcome
    func probeScreenRecording() -> PermissionProbeOutcome
    func probeMicrophone() -> PermissionProbeOutcome
    func probeFullDiskAccess() -> PermissionProbeOutcome
    @MainActor func probeFinderExtension() -> PermissionProbeOutcome
}

struct SystemPermissionProber: PermissionProbing {
    func probeAccessibility() -> PermissionProbeOutcome {
        if AXIsProcessTrusted() { return .granted }
        // Confirm usable AX access without prompting; trust preflight can stay stale.
        // Reading our own focused app can succeed without global access, so probe Finder.
        if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
            var windows: CFTypeRef?
            let app = AXUIElementCreateApplication(finder.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 0.12)
            let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            if err == .success && windows != nil {
                return .granted
            }
        }
        return .notGranted
    }

    func probeScreenRecording() -> PermissionProbeOutcome {
        CGPreflightScreenCaptureAccess() ? .granted : .notGranted
    }

    func probeMicrophone() -> PermissionProbeOutcome {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notGranted
        @unknown default: return .probeError("unknown microphone status")
        }
    }

    func probeFullDiskAccess() -> PermissionProbeOutcome {
        TrashFolders.state() != .unreadable ? .granted : .notGranted
    }

    @MainActor
    func probeFinderExtension() -> PermissionProbeOutcome {
        FIFinderSyncController.isExtensionEnabled ? .granted : .notGranted
    }
}

/// Abstraction allowing the onboarding wizard, Permission Center, and tests to inspect
/// and request individual system permissions without touching real TCC in automated tests.
@MainActor
protocol OnboardingPermissionProviding: AnyObject {
    var checking: Bool { get }
    var checkedAt: Date? { get }
    var statusPublisher: AnyPublisher<Void, Never> { get }
    func status(for kind: OnboardingPermissionKind) -> OnboardingPermissionStatus
    func isChecking(_ kind: OnboardingPermissionKind) -> Bool
    func canOfferRestartHint(for kind: OnboardingPermissionKind) -> Bool
    func refresh(kinds: Set<OnboardingPermissionKind>)
    func request(_ kind: OnboardingPermissionKind)
    func openSystemSettings(for kind: OnboardingPermissionKind)
    func restartApp()
}

extension OnboardingPermissionProviding {
    func refresh() {
        refresh(kinds: Set(OnboardingPermissionKind.allCases))
    }
}

/// One app identity and one cached snapshot, shared by every feature.
/// Probes strictly on demand per requested permission set with per-kind coalescing,
/// async cancellation, and generation guards.
@MainActor
final class PermissionCenter: ObservableObject, OnboardingPermissionProviding {
    static let shared = PermissionCenter()

    @Published private(set) var accessibility = false
    @Published private(set) var screen = false
    @Published private(set) var microphone = AVAuthorizationStatus.notDetermined
    @Published private(set) var finderEnabled = false
    /// Full Disk Access is the only thing that lets us read `~/.Trash`, so it is probed by
    /// trying exactly that. It is optional: only the Trash tile's "is there anything in it"
    /// depends on it.
    @Published private(set) var fullDisk = false
    @Published private(set) var checking = false
    @Published private(set) var checkedAt: Date?
    @Published private(set) var requestingScreen = false
    @Published private(set) var repairMessage: String?
    @Published private(set) var needsRestart = false
    @Published private(set) var statuses: [OnboardingPermissionKind: OnboardingPermissionStatus] = [:]
    /// Tracks permissions that were explicitly requested in this session only to offer a
    /// secondary non-intrusive restart hint if the user enabled the switch in System Settings
    /// and macOS has not refreshed the process token yet. Never mislabels refusal as `.needsRestart`.
    @Published private(set) var requestedKinds: Set<OnboardingPermissionKind> = []
    /// Tracks permissions that genuinely require a restart (e.g. after `repairLegacyGrants`
    /// reset TCC entries or when a prober reports `.needsRestart`).
    @Published private(set) var restartRequiredKinds: Set<OnboardingPermissionKind> = []

    private let prober: any PermissionProbing
    private var inFlightKinds: Set<OnboardingPermissionKind> = []
    private var pendingKinds: Set<OnboardingPermissionKind> = []
    private var kindGenerations: [OnboardingPermissionKind: UInt64] = [:]
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var monitoredKinds: Set<OnboardingPermissionKind> = []
    private var observer: NSObjectProtocol?
    private let checks = DispatchQueue(label: "dev.local.DesktopHub.permissions", qos: .utility)
    private let requests = DispatchQueue(label: "dev.local.DesktopHub.permission-requests", qos: .userInitiated)

    init(prober: any PermissionProbing = SystemPermissionProber()) {
        self.prober = prober
    }

    var statusPublisher: AnyPublisher<Void, Never> {
        objectWillChange.map { _ in () }.eraseToAnyPublisher()
    }

    func status(for kind: OnboardingPermissionKind) -> OnboardingPermissionStatus {
        if let recorded = statuses[kind] {
            if recorded == .granted { return .granted }
            if restartRequiredKinds.contains(kind) && recorded == .notGranted {
                return .needsRestart
            }
            return recorded
        }
        if inFlightKinds.contains(kind) { return .checking }
        return .notGranted
    }

    func isChecking(_ kind: OnboardingPermissionKind) -> Bool {
        inFlightKinds.contains(kind)
    }

    /// True when the permission either genuinely needs restart or was requested in this
    /// session for a restart-sensitive TCC service (Accessibility / Screen Recording) and
    /// remains not granted — allowing a subtle secondary "Restart if already enabled" option
    /// without mislabeling refusal as `.needsRestart`.
    func canOfferRestartHint(for kind: OnboardingPermissionKind) -> Bool {
        let current = status(for: kind)
        if current == .needsRestart { return true }
        guard current == .notGranted, requestedKinds.contains(kind) else { return false }
        return kind == .accessibility || kind == .screenRecording
    }

    func isGranted(_ kind: OnboardingPermissionKind) -> Bool {
        status(for: kind) == .granted
    }

    func request(_ kind: OnboardingPermissionKind) {
        switch kind {
        case .accessibility: requestAccessibility()
        case .screenRecording: requestScreen()
        case .finderExtension: manageFinder()
        case .microphone: requestMicrophone()
        case .fullDiskAccess: requestFullDisk()
        }
    }

    func openSystemSettings(for kind: OnboardingPermissionKind) {
        switch kind {
        case .accessibility: Permissions.openAccessibility()
        case .screenRecording: openScreenSettings()
        case .finderExtension: manageFinder()
        case .microphone:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        case .fullDiskAccess: Permissions.openFullDisk()
        }
    }

    func restartApp() { restart() }

    /// Starts or updates foreground monitoring strictly for `kinds`.
    /// When `kinds` is empty, removes the foreground observer and performs zero probes.
    func updateAutomaticMonitoring(kinds: Set<OnboardingPermissionKind>, triggerInitialCheck: Bool = true) {
        let added = kinds.subtracting(monitoredKinds)
        monitoredKinds = kinds
        if kinds.isEmpty {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            return
        }
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.monitoredKinds.isEmpty else { return }
                    self.refresh(kinds: self.monitoredKinds)
                }
            }
        }
        if triggerInitialCheck {
            let unchecked = kinds.filter { statuses[$0] == nil }
            let toProbe = added.union(unchecked)
            if !toProbe.isEmpty {
                refresh(kinds: toProbe)
            }
        }
    }

    func start(kinds: Set<OnboardingPermissionKind> = Set(OnboardingPermissionKind.allCases)) {
        updateAutomaticMonitoring(kinds: kinds, triggerInitialCheck: true)
    }

    /// Awaits all currently running checks for `kinds` (starting checks only for kinds that
    /// have neither been checked nor are currently in flight).
    func awaitCheck(kinds: Set<OnboardingPermissionKind> = Set(OnboardingPermissionKind.allCases)) async {
        guard !kinds.isEmpty else { return }
        let needStart = kinds.filter { !inFlightKinds.contains($0) && statuses[$0] == nil }
        if !needStart.isEmpty {
            refresh(kinds: needStart)
        }
        while !activeTasks.isEmpty {
            let snapshot = Array(activeTasks.values)
            for task in snapshot {
                await task.value
            }
        }
    }

    /// On-demand permission probe for `kinds` only.
    /// - Empty `kinds` returns immediately with zero background work.
    /// - Already in-flight kinds are coalesced into one trailing pass.
    /// - Each kind carries a monotonic generation so stale results never overwrite newer ones.
    func refresh(kinds: Set<OnboardingPermissionKind>) {
        guard !kinds.isEmpty else { return }
        let alreadyRunning = kinds.intersection(inFlightKinds)
        if !alreadyRunning.isEmpty {
            pendingKinds.formUnion(alreadyRunning)
        }
        let toStart = kinds.subtracting(inFlightKinds)
        guard !toStart.isEmpty else { return }

        var expectedGenerations: [OnboardingPermissionKind: UInt64] = [:]
        for kind in toStart {
            let nextGen = (kindGenerations[kind] ?? 0) &+ 1
            kindGenerations[kind] = nextGen
            expectedGenerations[kind] = nextGen
            inFlightKinds.insert(kind)
            if statuses[kind] == nil {
                statuses[kind] = .checking
            }
        }
        checking = !inFlightKinds.isEmpty

        let taskID = UUID()
        let prober = self.prober
        let bgKinds = toStart.subtracting([.finderExtension])
        let needsFinder = toStart.contains(.finderExtension)

        let task = Task { @MainActor [weak self] in
            var outcomes: [OnboardingPermissionKind: PermissionProbeOutcome] = [:]

            if !bgKinds.isEmpty {
                let bgResults: [OnboardingPermissionKind: PermissionProbeOutcome] = await withCheckedContinuation { continuation in
                    self?.checks.async {
                        var map: [OnboardingPermissionKind: PermissionProbeOutcome] = [:]
                        for kind in bgKinds {
                            switch kind {
                            case .accessibility: map[.accessibility] = prober.probeAccessibility()
                            case .screenRecording: map[.screenRecording] = prober.probeScreenRecording()
                            case .microphone: map[.microphone] = prober.probeMicrophone()
                            case .fullDiskAccess: map[.fullDiskAccess] = prober.probeFullDiskAccess()
                            case .finderExtension: break
                            }
                        }
                        continuation.resume(returning: map)
                    } ?? continuation.resume(returning: [:])
                }
                for (k, v) in bgResults { outcomes[k] = v }
            }

            guard let self, !Task.isCancelled else { return }

            if needsFinder {
                outcomes[.finderExtension] = prober.probeFinderExtension()
            }

            for kind in toStart {
                self.inFlightKinds.remove(kind)
                guard let expected = expectedGenerations[kind],
                      self.kindGenerations[kind] == expected,
                      let outcome = outcomes[kind] else {
                    continue
                }
                self.apply(outcome: outcome, for: kind)
            }

            self.activeTasks.removeValue(forKey: taskID)
            self.checkedAt = Date()
            self.checking = !self.inFlightKinds.isEmpty
            self.needsRestart = !self.restartRequiredKinds.isEmpty

            let trailing = self.pendingKinds.subtracting(self.inFlightKinds)
            if !trailing.isEmpty {
                self.pendingKinds.subtract(trailing)
                self.refresh(kinds: trailing)
            }
        }
        activeTasks[taskID] = task
    }

    private func apply(outcome: PermissionProbeOutcome, for kind: OnboardingPermissionKind) {
        let resolvedStatus = outcome.status
        statuses[kind] = resolvedStatus

        switch kind {
        case .accessibility:
            let granted = outcome == .granted
            if accessibility != granted { accessibility = granted }
        case .screenRecording:
            let granted = outcome == .granted
            if screen != granted { screen = granted }
        case .microphone:
            let av: AVAuthorizationStatus
            switch outcome {
            case .granted: av = .authorized
            case .denied: av = .denied
            case .restricted: av = .restricted
            default: av = .notDetermined
            }
            if microphone != av { microphone = av }
        case .fullDiskAccess:
            let granted = outcome == .granted
            if fullDisk != granted { fullDisk = granted }
        case .finderExtension:
            let granted = outcome == .granted
            if finderEnabled != granted { finderEnabled = granted }
        }

        if outcome == .granted {
            // Clear stale hints and restart flags immediately once permission is genuinely active.
            requestedKinds.remove(kind)
            restartRequiredKinds.remove(kind)
        } else if outcome == .needsRestart {
            restartRequiredKinds.insert(kind)
        } else if outcome == .denied || outcome == .restricted {
            // Refused or restricted by policy: never keep nudging the user to restart.
            requestedKinds.remove(kind)
            restartRequiredKinds.remove(kind)
        }
    }

    func authorizeNext() {
        if !accessibility {
            requestAccessibility()
        } else if !screen {
            requestScreen()
        } else {
            refresh(kinds: [.accessibility, .screenRecording])
        }
    }

    func requestAccessibility() {
        requestedKinds.insert(.accessibility)
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        Permissions.openAccessibility()
    }

    func requestScreen() {
        // This API may wait for a system response. Never block menu tracking or SwiftUI.
        requestedKinds.insert(.screenRecording)
        guard !requestingScreen else { openScreenSettings(); return }
        requestingScreen = true
        openScreenSettings()
        requests.async { [weak self] in
            _ = CGRequestScreenCaptureAccess()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.requestingScreen = false
                self.refresh(kinds: [.screenRecording])
            }
        }
    }

    func restart() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            Task { @MainActor in
                if let error {
                    self.repairMessage = error.localizedDescription
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    func repairLegacyGrants(english: Bool) {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let alert = NSAlert()
        alert.messageText = english ? "Re-register this app’s permissions?" : "重新登记本应用的权限？"
        alert.informativeText = english ? "This clears only Wisp’s Accessibility and Screen Recording grants. Then restart, choose Authorize and enable this app again in System Settings. Other apps and microphone access are unaffected." : "仅清除 Wisp 的辅助功能和屏幕录制旧授权。之后重启，点击“授权”，在系统设置中重新开启本应用。其他应用及麦克风授权不受影响。"
        alert.addButton(withTitle: english ? "Clear old grants" : "清除旧授权")
        alert.addButton(withTitle: english ? "Cancel" : "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            var failures: [String] = []
            for service in ["Accessibility", "ScreenCapture"] {
                let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                process.arguments = ["reset", service, bundleID]
                process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
                do { try process.run(); process.waitUntilExit(); if process.terminationStatus != 0 { failures.append(service) } }
                catch { failures.append(service) }
            }
            Task { @MainActor in
                if failures.isEmpty {
                    self.restartRequiredKinds.formUnion([.accessibility, .screenRecording])
                    self.needsRestart = true
                    self.repairMessage = english ? "Old grants cleared. Restart, then authorize again." : "旧授权已清除。请重启后重新授权。"
                } else {
                    self.repairMessage = (english ? "Unable to clear: " : "无法清除：") + failures.joined(separator: ", ")
                }
                self.refresh(kinds: [.accessibility, .screenRecording])
            }
        }
    }

    func requestFullDisk() {
        requestedKinds.insert(.fullDiskAccess)
        Permissions.openFullDisk()
    }

    func openScreenSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    func requestMicrophone() {
        let current = status(for: .microphone)
        if current == .denied || current == .restricted {
            openSystemSettings(for: .microphone)
            return
        }
        requestedKinds.insert(.microphone)
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            Task { @MainActor in
                self?.refresh(kinds: [.microphone])
            }
        }
    }

    func manageFinder() {
        requestedKinds.insert(.finderExtension)
        FIFinderSyncController.showExtensionManagementInterface()
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        monitoredKinds.removeAll()
        for kind in OnboardingPermissionKind.allCases {
            kindGenerations[kind] = (kindGenerations[kind] ?? 0) &+ 1
        }
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()
        inFlightKinds.removeAll()
        pendingKinds.removeAll()
        checking = false
    }
}
