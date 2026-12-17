import AppKit
import Combine
import SwiftUI
import HubCore

/// View model for Wisp's two-step setup assistant (used for both first-run onboarding
/// and settings-initiated re-runs). Keeps all draft mutations isolated from live modules
/// until the user explicitly confirms completion, probes permissions strictly on demand,
/// and performs all disk writes asynchronously off the main thread.
@MainActor
final class OnboardingSession: ObservableObject {
    let isFirstRun: Bool
    let initialEnabled: Set<HubModule>
    let initialLanguage: String
    let permissionContext: OnboardingPermissionContext

    @Published var step: OnboardingStep
    @Published var enabledModules: Set<HubModule>
    @Published var language: String
    @Published private(set) var permissionRevision = 0
    @Published private(set) var saveError: String?
    @Published private(set) var saveErrorIsCorruptedPreferences = false
    @Published private(set) var draftSaveError: String?
    @Published private(set) var flushingDraft = false
    @Published private(set) var pendingPermissionKind: OnboardingPermissionKind?
    @Published private(set) var committing = false
    @Published private(set) var completed = false

    private let permissions: any OnboardingPermissionProviding
    private let onDraftChanged: ((OnboardingDraft, Set<HubModule>, String, Bool) -> Void)?
    private let onFlushDraft: ((OnboardingDraft, Set<HubModule>, String, Bool) async throws -> Void)?
    private let onCommit: (OnboardingDraft, Set<HubModule>, String, Bool) async throws -> Void
    private let onBackupAndCommit: ((OnboardingDraft, Set<HubModule>, String, Bool) async throws -> Void)?
    private let onRevealPreferences: (() -> Void)?
    private let onCancel: (() -> Void)?
    private var permissionCancellable: AnyCancellable?
    private var draftErrorCancellable: AnyCancellable?
    private var foregroundObserver: NSObjectProtocol?
    private var stepGeneration: UInt64 = 0
    private var pendingActionGeneration: UInt64 = 0

    init(
        isFirstRun: Bool,
        draft: OnboardingDraft,
        initialEnabled: Set<HubModule>? = nil,
        initialLanguage: String? = nil,
        permissionContext: OnboardingPermissionContext = OnboardingPermissionContext(),
        permissions: (any OnboardingPermissionProviding)? = nil,
        draftErrorPublisher: AnyPublisher<String?, Never>? = nil,
        onDraftChanged: ((OnboardingDraft, Set<HubModule>, String, Bool) -> Void)? = nil,
        onFlushDraft: ((OnboardingDraft, Set<HubModule>, String, Bool) async throws -> Void)? = nil,
        onCommit: @escaping (OnboardingDraft, Set<HubModule>, String, Bool) async throws -> Void,
        onBackupAndCommit: ((OnboardingDraft, Set<HubModule>, String, Bool) async throws -> Void)? = nil,
        onRevealPreferences: (() -> Void)? = nil,
        onCancel: (() -> Void)? = nil
    ) {
        let resolvedPermissions = permissions ?? PermissionCenter.shared
        self.isFirstRun = isFirstRun
        self.initialEnabled = initialEnabled ?? draft.enabled
        self.initialLanguage = initialLanguage ?? draft.language
        self.permissionContext = permissionContext
        self.step = draft.step
        self.enabledModules = draft.enabled
        self.language = draft.language
        self.permissions = resolvedPermissions
        self.onDraftChanged = onDraftChanged
        self.onFlushDraft = onFlushDraft
        self.onCommit = onCommit
        self.onBackupAndCommit = onBackupAndCommit
        self.onRevealPreferences = onRevealPreferences
        self.onCancel = onCancel

        self.permissionCancellable = resolvedPermissions.statusPublisher.sink { [weak self] _ in
            self?.permissionRevision &+= 1
        }
        if let draftErrorPublisher {
            self.draftErrorCancellable = draftErrorPublisher.sink { [weak self] err in
                self?.draftSaveError = err
            }
        }
        if draft.step == .permissions {
            activatePermissionObservation()
        }
    }

    deinit {
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
        permissionCancellable?.cancel()
        draftErrorCancellable?.cancel()
    }

    var english: Bool { language == "en" }
    func text(_ zh: String, _ en: String) -> String { english ? en : zh }

    var currentDraft: OnboardingDraft {
        OnboardingDraft(step: step, enabled: enabledModules, language: language)
    }

    var permissionPlan: OnboardingPermissionPlan {
        OnboardingPermissionPlanner.plan(for: enabledModules, context: permissionContext)
    }

    var relevantPermissionKinds: Set<OnboardingPermissionKind> {
        OnboardingPermissionPlanner.relevantPermissionKinds(for: enabledModules, context: permissionContext)
    }

    var selectedCount: Int { enabledModules.count }
    var totalCount: Int { HubModule.allCases.count }
    var isCheckingPermissions: Bool {
        relevantPermissionKinds.contains { permissions.isChecking($0) }
    }
    var lastCheckedAt: Date? { permissions.checkedAt }

    func permissionStatus(_ kind: OnboardingPermissionKind) -> OnboardingPermissionStatus {
        permissions.status(for: kind)
    }

    func canOfferRestartHint(for kind: OnboardingPermissionKind) -> Bool {
        permissions.canOfferRestartHint(for: kind)
    }

    var allRequiredGranted: Bool {
        permissionPlan.required.allSatisfy { permissions.status(for: $0.kind).isGranted }
    }

    var hasAnyNeedsRestart: Bool {
        permissionPlan.all.contains { permissions.status(for: $0.kind) == .needsRestart }
    }

    var hasAnyRestartHint: Bool {
        permissionPlan.all.contains { canOfferRestartHint(for: $0.kind) }
    }

    func isEnabled(_ module: HubModule) -> Bool {
        enabledModules.contains(module)
    }

    func setEnabled(_ module: HubModule, _ on: Bool) {
        guard !committing else { return }
        let changed: Bool
        if on {
            changed = enabledModules.insert(module).inserted
        } else {
            changed = enabledModules.remove(module) != nil
        }
        guard changed else { return }
        invalidatePendingPermissionActions()
        saveError = nil
        saveErrorIsCorruptedPreferences = false
        persistDraft()
    }

    func toggle(_ module: HubModule) {
        setEnabled(module, !isEnabled(module))
    }

    func restoreRecommended() {
        guard !committing else { return }
        let recommended = OnboardingPermissionPlanner.recommendedModules
        guard enabledModules != recommended else { return }
        invalidatePendingPermissionActions()
        enabledModules = recommended
        saveError = nil
        saveErrorIsCorruptedPreferences = false
        persistDraft()
    }

    func disableAll() {
        guard !committing else { return }
        guard !enabledModules.isEmpty else { return }
        invalidatePendingPermissionActions()
        enabledModules = []
        saveError = nil
        saveErrorIsCorruptedPreferences = false
        persistDraft()
    }

    func setLanguage(_ next: String) {
        guard !committing else { return }
        let normalized = next == "en" ? "en" : "zh-Hans"
        guard language != normalized else { return }
        invalidatePendingPermissionActions()
        language = normalized
        persistDraft()
    }

    func goNext() {
        guard !committing, step == .chooseModules else { return }
        invalidatePendingPermissionActions()
        stepGeneration &+= 1
        step = .permissions
        saveError = nil
        saveErrorIsCorruptedPreferences = false
        persistDraft()
        activatePermissionObservation()
    }

    func goBack() {
        guard !committing, step == .permissions else { return }
        invalidatePendingPermissionActions()
        stepGeneration &+= 1
        step = .chooseModules
        saveError = nil
        saveErrorIsCorruptedPreferences = false
        deactivatePermissionObservation()
        persistDraft()
    }

    /// Probes strictly the permission kinds relevant to currently selected modules.
    func refreshPermissions() {
        let kinds = relevantPermissionKinds
        guard !kinds.isEmpty else { return }
        permissions.refresh(kinds: kinds)
    }

    func refreshPermission(_ kind: OnboardingPermissionKind) {
        permissions.refresh(kinds: [kind])
    }

    /// Persists the latest draft FIRST and invokes `permissions.request(kind)` ONLY if the
    /// exact snapshot succeeds and remains current (never firing on failure or invalidation).
    @discardableResult
    func requestPermission(_ kind: OnboardingPermissionKind) async -> Bool {
        await performAfterPersistingDraft(for: kind) { [weak self] in
            self?.permissions.request(kind)
        }
    }

    /// Persists the latest draft FIRST and opens System Settings ONLY if the exact snapshot
    /// succeeds and remains current.
    @discardableResult
    func openSystemSettings(_ kind: OnboardingPermissionKind) async -> Bool {
        await performAfterPersistingDraft(for: kind) { [weak self] in
            self?.permissions.openSystemSettings(for: kind)
        }
    }

    /// Retries persisting the current draft on demand.
    @discardableResult
    func retrySaveDraft() async -> Bool {
        guard !flushingDraft, !committing, !completed else { return false }
        let actionGen = pendingActionGeneration
        flushingDraft = true
        defer {
            if pendingActionGeneration == actionGen {
                flushingDraft = false
            }
        }
        do {
            try await onFlushDraft?(currentDraft, initialEnabled, initialLanguage, isFirstRun)
            guard pendingActionGeneration == actionGen else { return false }
            draftSaveError = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            if pendingActionGeneration == actionGen {
                draftSaveError = formatError(error)
            }
            return false
        }
    }

    /// Confirms the latest draft is durably written BEFORE restarting Wisp.
    /// If saving fails or is superseded by user navigation/changes, refuses to restart.
    @discardableResult
    func restartForPermissions() async -> Bool {
        await performAfterPersistingDraft(for: nil) { [weak self] in
            self?.permissions.restartApp()
        }
    }

    private func invalidatePendingPermissionActions() {
        pendingActionGeneration &+= 1
        flushingDraft = false
        pendingPermissionKind = nil
    }

    private func performAfterPersistingDraft(
        for kind: OnboardingPermissionKind?,
        action: @escaping () -> Void
    ) async -> Bool {
        // Coalesce rapid repeat clicks while a draft flush is already in flight.
        guard !flushingDraft, !committing, !completed else { return false }
        let actionGen = pendingActionGeneration
        let snapshotDraft = currentDraft
        let snapshotStep = step
        let snapshotEnabled = enabledModules
        let snapshotLanguage = language

        flushingDraft = true
        pendingPermissionKind = kind
        draftSaveError = nil
        defer {
            if pendingActionGeneration == actionGen {
                flushingDraft = false
                pendingPermissionKind = nil
            }
        }

        do {
            try await onFlushDraft?(snapshotDraft, initialEnabled, initialLanguage, isFirstRun)
        } catch is CancellationError {
            // Superseded by newer selection/navigation/cancel: never execute stale action.
            return false
        } catch {
            if pendingActionGeneration == actionGen {
                draftSaveError = formatError(error)
            }
            return false
        }

        // Verify the user did not navigate back, cancel, commit, or alter choices while saving.
        guard !completed,
              !committing,
              pendingActionGeneration == actionGen,
              step == snapshotStep,
              enabledModules == snapshotEnabled,
              language == snapshotLanguage else {
            return false
        }

        draftSaveError = nil
        action()
        return true
    }

    /// Commits the setup asynchronously off the main thread. Prevents duplicate commits,
    /// preserves all selections and original files on error, and surfaces recovery actions
    /// if `preferences.json` was unreadable.
    @discardableResult
    func finish() async -> Bool {
        guard !committing, !completed else { return false }
        invalidatePendingPermissionActions()
        committing = true
        saveError = nil
        saveErrorIsCorruptedPreferences = false
        do {
            try await onCommit(currentDraft, initialEnabled, initialLanguage, isFirstRun)
            completed = true
            committing = false
            teardown()
            return true
        } catch let protection as PreferencesProtectionError {
            committing = false
            if case .unreadableExistingPreferences = protection {
                saveErrorIsCorruptedPreferences = true
            }
            saveError = protection.message(english: english)
            return false
        } catch {
            committing = false
            saveError = error.localizedDescription
            return false
        }
    }

    /// Explicit user-confirmed recovery when `preferences.json` is unreadable: backs up
    /// the original corrupted bytes first, then applies current onboarding selections.
    @discardableResult
    func backupCorruptedAndFinish() async -> Bool {
        guard !committing, !completed, let onBackupAndCommit else { return false }
        committing = true
        saveError = nil
        do {
            try await onBackupAndCommit(currentDraft, initialEnabled, initialLanguage, isFirstRun)
            completed = true
            committing = false
            saveErrorIsCorruptedPreferences = false
            teardown()
            return true
        } catch {
            committing = false
            saveError = formatError(error)
            return false
        }
    }

    func revealCorruptedPreferences() {
        onRevealPreferences?()
    }

    func cancelRerun() {
        guard !isFirstRun, !committing else { return }
        invalidatePendingPermissionActions()
        teardown()
        onCancel?()
    }

    func teardown() {
        deactivatePermissionObservation()
        permissionCancellable?.cancel()
        permissionCancellable = nil
        draftErrorCancellable?.cancel()
        draftErrorCancellable = nil
    }

    private func formatError(_ error: Error) -> String {
        if let protection = error as? PreferencesProtectionError {
            return protection.message(english: english)
        }
        return error.localizedDescription
    }

    private func persistDraft() {
        onDraftChanged?(currentDraft, initialEnabled, initialLanguage, isFirstRun)
    }

    private func activatePermissionObservation() {
        let kinds = relevantPermissionKinds
        guard !kinds.isEmpty else {
            deactivatePermissionObservation()
            return
        }
        permissions.refresh(kinds: kinds)
        guard foregroundObserver == nil else { return }
        let capturedGen = stepGeneration
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.step == .permissions,
                      self.stepGeneration == capturedGen else { return }
                let needed = self.relevantPermissionKinds
                guard !needed.isEmpty else { return }
                self.permissions.refresh(kinds: needed)
            }
        }
    }

    private func deactivatePermissionObservation() {
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
            self.foregroundObserver = nil
        }
    }
}

// MARK: - Root Window Switcher

/// Hosts either the two-step setup assistant or the standard Settings split view inside
/// the exact same native `HubSettingsWindow`, avoiding a second window or flash on finish.
struct MainWindowRootView: View {
    @ObservedObject var coordinator: HubCoordinator
    @ObservedObject var state: HubState

    var body: some View {
        if let session = coordinator.onboardingSession {
            OnboardingView(session: session)
        } else {
            DashboardView(coordinator: coordinator, state: state)
        }
    }
}

// MARK: - Two-Step Onboarding View

struct OnboardingView: View {
    @ObservedObject var session: OnboardingSession
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let contentMaxWidth: CGFloat = 760

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(colorScheme == .dark ? 0.25 : 0.45)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let draftError = session.draftSaveError {
                        draftSaveErrorCard(draftError)
                    }
                    switch session.step {
                    case .chooseModules:
                        stepOneContent
                    case .permissions:
                        stepTwoContent
                    }
                }
                .frame(maxWidth: Self.contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(colorScheme == .dark ? 0.25 : 0.45)
            footerBar
        }
        .background(SettingsStyle.canvasBackground.ignoresSafeArea())
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: session.step)
        .onDisappear {
            if session.completed { session.teardown() }
        }
    }

    // MARK: Top Header & Step Indicator

    private var headerBar: some View {
        ViewThatFits(in: .horizontal) {
            headerRow(compact: false)
            headerRow(compact: true)
        }
        .padding(.horizontal, 22)
        .padding(.top, 36)
        .padding(.bottom, 12)
        .background {
            if reduceTransparency {
                Color(nsColor: .windowBackgroundColor)
            } else {
                Rectangle().fill(.ultraThinMaterial)
            }
        }
    }

    private func headerRow(compact: Bool) -> some View {
        HStack(spacing: compact ? 10 : 14) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                Text("Wisp")
                    .font(.system(size: 15, weight: .bold))
            }
            .fixedSize()

            Spacer(minLength: 8)

            stepIndicator(compact: compact)

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                languageControl
                if !session.isFirstRun {
                    Button(session.text("取消", "Cancel")) {
                        session.cancelRerun()
                    }
                    .controlSize(.small)
                    .disabled(session.committing)
                    .keyboardShortcut(.escape, modifiers: [])
                }
            }
            .fixedSize()
        }
    }

    private func stepIndicator(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            stepPill(
                number: "1",
                title: session.text("选择功能", "Features"),
                active: session.step == .chooseModules,
                completed: session.step == .permissions,
                compact: compact
            )
            Image(systemName: "chevron.right")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(colorScheme == .dark ? Color.white.opacity(0.35) : Color.black.opacity(0.28))
                .accessibilityHidden(true)
            stepPill(
                number: "2",
                title: session.text("系统权限", "Permissions"),
                active: session.step == .permissions,
                completed: false,
                compact: compact
            )
        }
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.vertical, 6)
        .background {
            if reduceTransparency {
                Capsule().fill(Color(nsColor: .controlBackgroundColor))
            } else {
                Capsule().fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.78))
            }
        }
        .overlay(
            Capsule().strokeBorder(
                colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.08),
                lineWidth: 0.75
            )
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.18 : 0.04), radius: 3, y: 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            session.step == .chooseModules
                ? session.text("第 1 步，共 2 步：选择功能", "Step 1 of 2: Choose features")
                : session.text("第 2 步，共 2 步：系统权限", "Step 2 of 2: System permissions")
        )
    }

    private func stepPill(number: String, title: String, active: Bool, completed: Bool, compact: Bool) -> some View {
        let activeText = colorScheme == .dark ? Color.white : Color.primary
        let inactiveText = colorScheme == .dark ? Color.white.opacity(0.62) : Color.secondary
        return HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(completed ? SettingsStyle.brand : (active ? Color.accentColor : (colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10))))
                    .frame(width: 18, height: 18)
                if completed {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                } else {
                    Text(number)
                        .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(active ? Color.white : inactiveText)
                }
            }
            if !compact || active {
                Text(title)
                    .font(.system(size: 12, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? activeText : inactiveText)
                    .lineLimit(1)
            }
        }
    }

    private var languageControl: some View {
        Menu {
            Button {
                session.setLanguage("zh-Hans")
            } label: {
                if !session.english { Label("简体中文", systemImage: "checkmark") }
                else { Text("简体中文") }
            }
            Button {
                session.setLanguage("en")
            } label: {
                if session.english { Label("English", systemImage: "checkmark") }
                else { Text("English") }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "globe")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(session.english ? "English" : "简体中文")
                    .font(.system(size: 11.5, weight: .medium))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                (colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09), lineWidth: 0.6)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .disabled(session.committing)
        .accessibilityLabel(session.text("切换语言", "Language"))
        .accessibilityIdentifier("onboarding.language")
    }

    // MARK: Step 1 — Choose Features

    private var stepOneContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(session.text("打造你的 Wisp", "Build Your Wisp"))
                    .font(.system(size: 24, weight: .bold))
                Text(session.text(
                    "选择你需要的桌面工具，其他功能随时可以在设置中开启。",
                    "Choose the desktop tools you need. Other modules can be enabled anytime in Settings."
                ))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            ViewThatFits(in: .horizontal) {
                stepOneControls(compact: false)
                stepOneControls(compact: true)
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 270), spacing: 10, alignment: .top)],
                spacing: 10
            ) {
                ForEach(HubModule.allCases) { module in
                    moduleCard(module)
                }
            }
        }
    }

    private func stepOneControls(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Text(session.text(
                "已选择 \(session.selectedCount) / \(session.totalCount) 项",
                "\(session.selectedCount) of \(session.totalCount) selected"
            ))
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(session.selectedCount > 0 ? SettingsStyle.brand : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                (session.selectedCount > 0 ? SettingsStyle.brand.opacity(0.13) : Color.primary.opacity(0.06)),
                in: Capsule()
            )
            .accessibilityIdentifier("onboarding.selectedCount")

            Spacer(minLength: 6)

            Button(session.text("恢复推荐", "Recommended")) {
                session.restoreRecommended()
            }
            .controlSize(.small)
            .disabled(session.committing || session.enabledModules == OnboardingPermissionPlanner.recommendedModules)
            .accessibilityIdentifier("onboarding.preset.recommended")

            Button(session.text("全部关闭", "Turn all off")) {
                session.disableAll()
            }
            .controlSize(.small)
            .disabled(session.committing || session.enabledModules.isEmpty)
            .accessibilityIdentifier("onboarding.preset.none")
        }
        .padding(.vertical, compact ? 2 : 0)
    }

    private func moduleCard(_ module: HubModule) -> some View {
        let on = session.isEnabled(module)
        let title = module.title(english: session.english)
        let desc = onboardingModuleDescription(module, english: session.english)
        return HStack(alignment: .center, spacing: 12) {
            SettingsAppIconBadge(
                symbol: module.symbol,
                color: settingsModuleColor(module),
                size: 32,
                enabled: on
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(on ? .primary : .secondary)
                    .lineLimit(1)
                Text(desc)
                    .font(SettingsStyle.detail)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Toggle(title, isOn: Binding(
                get: { session.isEnabled(module) },
                set: { session.setEnabled(module, $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(session.committing)
            .accessibilityIdentifier("onboarding.module.\(module.rawValue)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 66, alignment: .leading)
        .modifier(SettingsCardSurface(cornerRadius: 13))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(
                    on ? Color.accentColor.opacity(colorScheme == .dark ? 0.34 : 0.24) : Color.clear,
                    lineWidth: 1
                )
        )
        .opacity(on ? 1.0 : (colorScheme == .dark ? 0.78 : 0.86))
        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .onTapGesture { session.toggle(module) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(on ? session.text("已开启", "On") : session.text("已关闭", "Off"))
        .accessibilityHint(desc)
    }

    // MARK: Step 2 — System Permissions

    private var stepTwoContent: some View {
        let _ = session.permissionRevision
        let plan = session.permissionPlan

        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(session.text("让 Wisp 正常工作", "Let Wisp Work Smoothly"))
                        .font(.system(size: 24, weight: .bold))
                    Text(stepTwoSubtitle(plan: plan))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if !plan.isEmpty {
                    HStack(spacing: 6) {
                        if session.isCheckingPermissions {
                            ProgressView().controlSize(.small)
                        }
                        Button {
                            session.refreshPermissions()
                        } label: {
                            Label(session.text("重新检测", "Check again"), systemImage: "arrow.clockwise")
                        }
                        .controlSize(.small)
                        .disabled(session.isCheckingPermissions || session.committing)
                        .accessibilityIdentifier("onboarding.permissions.refresh")
                    }
                    .padding(.top, 4)
                }
            }

            if plan.isEmpty {
                noPermissionsCard
            } else {
                if !plan.required.isEmpty {
                    permissionSection(
                        title: session.text("所选功能需要的权限", "Required for Selected Features"),
                        items: plan.required
                    )
                }
                if !plan.optional.isEmpty {
                    permissionSection(
                        title: session.text("可选增强权限", "Optional Enhancements"),
                        items: plan.optional
                    )
                }
                if session.hasAnyRestartHint {
                    restartHintCard
                }
            }

            if let saveError = session.saveError {
                saveErrorCard(saveError)
            }
        }
    }

    private func stepTwoSubtitle(plan: OnboardingPermissionPlan) -> String {
        if plan.isEmpty {
            return session.text(
                "你选择的 \(session.selectedCount) 项功能均无需额外系统权限。",
                "None of your \(session.selectedCount) selected modules require extra system permissions."
            )
        }
        return session.text(
            "仅列出与你所选功能相关的系统权限。点击单一项即可前往系统设置，返回后自动重新检测，也可先跳过稍后补授。",
            "Only permissions used by your selected features are listed. Click an item to open System Settings; Wisp rechecks automatically when you return, or you can authorize later."
        )
    }

    private var noPermissionsCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(SettingsStyle.brand.opacity(0.15))
                    .frame(width: 44, height: 44)
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(SettingsStyle.brand)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(session.text("无需额外系统权限", "No extra permissions needed"))
                    .font(.system(size: 14.5, weight: .semibold))
                Text(session.text(
                    "当前所选功能可以直接开始使用。如果以后在设置中开启其他功能，可以随时在「权限中心」按需授权。",
                    "Your selected features are ready to use right away. If you enable other modules later, you can grant permissions anytime in Permissions."
                ))
                .font(SettingsStyle.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .modifier(SettingsCardSurface(cornerRadius: 14))
        .accessibilityIdentifier("onboarding.permissions.empty")
    }

    private func permissionSection(title: String, items: [OnboardingPermissionItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(SettingsStyle.sectionTitle)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    permissionRow(item)
                    if idx < items.count - 1 {
                        Divider().padding(.leading, 56).opacity(colorScheme == .dark ? 0.35 : 0.65)
                    }
                }
            }
            .modifier(SettingsCardSurface(cornerRadius: 14))
        }
    }

    private func permissionRow(_ item: OnboardingPermissionItem) -> some View {
        let status = session.permissionStatus(item.kind)
        return HStack(alignment: .top, spacing: 12) {
            permissionIcon(item.kind, granted: status.isGranted)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    Text(item.kind.title(english: session.english))
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    statusBadge(status)
                    Spacer(minLength: 8)
                    permissionAction(item, status: status)
                }

                OnboardingChipFlowLayout(horizontalSpacing: 5, verticalSpacing: 5) {
                    ForEach(item.requiredModules) { module in
                        moduleTag(module, required: true, mixed: !item.optionalModules.isEmpty)
                    }
                    ForEach(item.optionalModules) { module in
                        moduleTag(module, required: false, mixed: !item.requiredModules.isEmpty)
                    }
                }

                Text(item.purposeSummary(english: session.english))
                    .font(SettingsStyle.detail)
                    .foregroundStyle(.primary.opacity(0.86))
                    .fixedSize(horizontal: false, vertical: true)

                if let guidance = status.guidance(for: item.kind, english: session.english) {
                    Text(guidance)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(status.isProbeError ? Color.red : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !status.isGranted {
                    Text(item.declineImpact(english: session.english))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 13)
        .accessibilityIdentifier("onboarding.permission.\(item.kind.rawValue)")
    }

    private func permissionIcon(_ kind: OnboardingPermissionKind, granted: Bool) -> some View {
        SettingsAppIconBadge(
            symbol: kind.symbol,
            color: granted ? SettingsStyle.brand : permissionAccent(kind),
            size: 30,
            enabled: true
        )
    }

    private func permissionAccent(_ kind: OnboardingPermissionKind) -> Color {
        switch kind {
        case .accessibility: return .indigo
        case .screenRecording: return .red
        case .finderExtension: return .orange
        case .microphone: return .pink
        case .fullDiskAccess: return .gray
        }
    }

    private func moduleTag(_ module: HubModule, required: Bool, mixed: Bool) -> some View {
        let suffix = mixed ? (required ? session.text("·必需", " · req") : session.text("·可选", " · opt")) : ""
        let reqForeground = colorScheme == .dark ? Color(red: 0.50, green: 0.77, blue: 1.0) : Color.accentColor
        let reqBackground = colorScheme == .dark ? Color(red: 0.24, green: 0.54, blue: 1.0).opacity(0.22) : Color.accentColor.opacity(0.11)
        let optForeground = colorScheme == .dark ? Color.white.opacity(0.72) : Color.secondary
        let optBackground = colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.055)
        return Text(module.title(english: session.english) + suffix)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(required ? reqForeground : optForeground)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                required ? reqBackground : optBackground,
                in: Capsule()
            )
    }

    private func statusBadge(_ status: OnboardingPermissionStatus) -> some View {
        let color: Color
        let symbol: String
        switch status {
        case .checking:
            color = .secondary; symbol = "ellipsis.circle"
        case .granted:
            color = SettingsStyle.brand; symbol = "checkmark.circle.fill"
        case .notGranted:
            color = .secondary; symbol = "circle.dashed"
        case .denied:
            color = .orange; symbol = "xmark.circle.fill"
        case .restricted:
            color = .orange; symbol = "lock.circle.fill"
        case .needsRestart:
            color = .orange; symbol = "arrow.clockwise.circle.fill"
        case .probeError:
            color = .red; symbol = "exclamationmark.triangle.fill"
        }
        return HStack(spacing: 3.5) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
            Text(status.label(english: session.english))
                .font(.system(size: 10.5, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(color.opacity(0.13), in: Capsule())
    }

    @ViewBuilder
    private func permissionAction(_ item: OnboardingPermissionItem, status: OnboardingPermissionStatus) -> some View {
        switch status {
        case .granted:
            Label(session.text("已就绪", "Ready"), systemImage: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SettingsStyle.brand)
        case .checking:
            ProgressView().controlSize(.small)
        case .denied:
            Button {
                Task { await session.openSystemSettings(item.kind) }
            } label: {
                if session.pendingPermissionKind == item.kind {
                    ProgressView().controlSize(.small)
                } else {
                    Text(session.text("前往系统设置", "System Settings"))
                }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .disabled(session.committing || session.flushingDraft)
            .accessibilityIdentifier("onboarding.settings.\(item.kind.rawValue)")
        case .restricted:
            Button {
                Task { await session.openSystemSettings(item.kind) }
            } label: {
                if session.pendingPermissionKind == item.kind {
                    ProgressView().controlSize(.small)
                } else {
                    Text(session.text("查看说明", "Settings"))
                }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .disabled(session.committing || session.flushingDraft)
        case .needsRestart:
            HStack(spacing: 6) {
                Button(session.text("重启并检测", "Restart & Recheck")) {
                    Task { await session.restartForPermissions() }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(session.flushingDraft || session.committing)
                Button(session.text("系统设置", "Settings")) {
                    Task { await session.openSystemSettings(item.kind) }
                }
                .controlSize(.small)
                .disabled(session.flushingDraft || session.committing)
            }
        case .probeError:
            Button(session.text("重新检测", "Check again")) {
                session.refreshPermission(item.kind)
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .disabled(session.committing || session.flushingDraft)
            .accessibilityIdentifier("onboarding.retry.\(item.kind.rawValue)")
        case .notGranted:
            Button {
                Task { await session.requestPermission(item.kind) }
            } label: {
                if session.pendingPermissionKind == item.kind {
                    ProgressView().controlSize(.small)
                } else {
                    Text(actionTitle(for: item.kind))
                }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .disabled(session.committing || session.flushingDraft)
            .accessibilityIdentifier("onboarding.authorize.\(item.kind.rawValue)")
        }
    }

    private func actionTitle(for kind: OnboardingPermissionKind) -> String {
        switch kind {
        case .finderExtension:
            return session.text("管理扩展", "Manage")
        default:
            return session.text("前往授权", "Authorize")
        }
    }

    private var restartHintCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.text("已在系统设置开启但状态尚未刷新？", "Already enabled in System Settings?"))
                    .font(.system(size: 12.5, weight: .semibold))
                Text(session.text(
                    "macOS 对辅助功能与屏幕录制有时需要重启进程才生效。重启前会先确认保存进度，重启后自动回到当前步骤。",
                    "macOS sometimes requires restarting the app after enabling Accessibility or Screen Recording. Wisp verifies your progress is saved before restarting."
                ))
                .font(SettingsStyle.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                Task { await session.restartForPermissions() }
            } label: {
                if session.flushingDraft {
                    ProgressView().controlSize(.small)
                } else {
                    Text(session.text("重启并检测", "Restart & Recheck"))
                }
            }
            .controlSize(.small)
            .disabled(session.flushingDraft || session.committing)
        }
        .padding(14)
        .modifier(SettingsCardSurface(cornerRadius: 12))
    }

    private func draftSaveErrorCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.orange)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(session.text("当前进度暂未写入磁盘", "Setup progress could not be saved"))
                    .font(.system(size: 12.5, weight: .semibold))
                Text(message)
                    .font(SettingsStyle.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(session.text("重试保存", "Retry Save")) {
                Task { await session.retrySaveDraft() }
            }
            .controlSize(.small)
            .disabled(session.flushingDraft || session.committing)
        }
        .padding(13)
        .background(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.8)
        )
    }

    private func saveErrorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.red)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.saveErrorIsCorruptedPreferences
                         ? session.text("原有配置文件无法读取，已阻止覆盖", "Existing preferences are unreadable and protected")
                         : session.text("保存配置失败", "Could not save configuration"))
                        .font(.system(size: 13, weight: .semibold))
                    Text(message)
                        .font(SettingsStyle.detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if session.saveErrorIsCorruptedPreferences {
                    Button(session.text("在访达中查看原文件", "Reveal in Finder")) {
                        session.revealCorruptedPreferences()
                    }
                    .controlSize(.small)
                    .disabled(session.committing)

                    Button(session.text("备份原文件并应用当前配置", "Back Up & Apply")) {
                        Task { await session.backupCorruptedAndFinish() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(session.committing)
                } else {
                    Button(session.text("重试保存", "Retry")) {
                        Task { await session.finish() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(session.committing)
                }
            }
        }
        .padding(14)
        .background(Color.red.opacity(colorScheme == .dark ? 0.16 : 0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.red.opacity(0.34), lineWidth: 0.8)
        )
    }

    // MARK: Fixed Footer Bar

    private var footerBar: some View {
        HStack(spacing: 10) {
            switch session.step {
            case .chooseModules:
                Text(session.isFirstRun
                     ? session.text("确认完成前不会启动后台模块、注册快捷键或修改系统设置。", "No modules, shortcuts, or system changes start until you finish.")
                     : session.text("取消不会改变现有配置；确认后仅更新变更的模块。", "Canceling keeps your existing settings; finishing merges only changed modules."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button(session.text("继续", "Continue")) {
                    session.goNext()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(session.committing)
                .keyboardShortcut(.return, modifiers: [])
                .accessibilityIdentifier("onboarding.action.next")

            case .permissions:
                Button(session.text("上一步", "Back")) {
                    session.goBack()
                }
                .controlSize(.large)
                .disabled(session.committing || session.flushingDraft)
                .accessibilityIdentifier("onboarding.action.back")

                Spacer(minLength: 12)

                if !session.permissionPlan.isEmpty && !session.allRequiredGranted {
                    Button(session.text("稍后设置并进入", "Set up later")) {
                        Task { await session.finish() }
                    }
                    .controlSize(.large)
                    .disabled(session.committing || session.flushingDraft)
                    .accessibilityIdentifier("onboarding.action.later")
                }

                Button {
                    Task { await session.finish() }
                } label: {
                    if session.committing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(session.text("正在保存…", "Saving…"))
                        }
                    } else {
                        Text(session.text("完成", "Finish"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(session.committing || session.flushingDraft)
                .keyboardShortcut(.return, modifiers: [])
                .accessibilityIdentifier("onboarding.action.finish")
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background {
            if reduceTransparency {
                Color(nsColor: .windowBackgroundColor)
            } else {
                Rectangle().fill(.ultraThinMaterial)
            }
        }
    }
}

/// Concise, consistent module descriptions shared by onboarding Step 1.
func onboardingModuleDescription(_ module: HubModule, english: Bool) -> String {
    switch module {
    case .dock:
        return english ? "Pinned apps, folder stacks and window previews at screen edge." : "常用应用、文件夹堆栈与窗口预览的桌面应用栏。"
    case .launcher:
        return english ? "Classic full-screen Launchpad with pinyin search and folders." : "经典全屏启动台，支持拼音搜索与文件夹整理。"
    case .switcher:
        return english ? "Switch windows by title, filter by app, or use Workbenches." : "按标题快速搜窗切换，支持应用筛选与工作台。"
    case .layout:
        return english ? "Snap windows to edges/thirds, move displays and restore positions." : "分屏、边缘吸附、跨屏移动与一键恢复窗口位置。"
    case .capture:
        return english ? "Area/window capture, annotations, scrolling capture, OCR and translation." : "框选截图、标注、滚动长截图、识字与翻译。"
    case .recorder:
        return english ? "Record area, window or display to MP4/GIF with audio and trimming." : "录制区域、窗口或整屏，支持声音、暂停与裁剪。"
    case .files:
        return english ? "Finder right-click templates, copy path, terminal and archive tools." : "访达右键新建文件、复制路径、终端与压缩解压。"
    case .mouse:
        return english ? "Independent physical mouse scroll direction, speed and smoothness." : "独立物理鼠标滚动方向、速度与平滑增强。"
    case .shelf:
        return english ? "Park files temporarily across apps and drag them out later." : "跨应用临时暂存文件，随时拖出使用。"
    }
}

/// Lightweight wrapping flow layout for Step 2 module chips so tags never clip or
/// wrap awkwardly inside narrow capsules.
private struct OnboardingChipFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 5
    var verticalSpacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
        return CGSize(width: min(maxWidth, usedWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
    }
}
