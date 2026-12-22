import AppKit
import SwiftUI
import Combine
import Carbon
import HubCore
import OSLog
import QuartzCore

/// What the settings window is showing. One value instead of a set of
/// booleans, so the sidebar can never highlight two entries at once.
enum HubRoute: Hashable {
    case overview
    case module(HubModule)
    case shortcuts
    case permissions
}

/// The settings window. Panel shortcuts activate the app, and AppKit then raises the
/// main window with them. Ordering is refused until a settings command asks for it,
/// so a switcher or capture gesture cannot leave the settings window on screen.
final class HubSettingsWindow: NSWindow {
    static weak var current: HubSettingsWindow?
    /// Set when the shortcut was pressed while this window was key, so dismissing
    /// the panel can return here. A gesture that started in another app leaves it false.
    var restoreAfterPanel = false
    var suppressesOrdering = false
    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if suppressesOrdering, place != .out { return }
        super.order(place, relativeTo: otherWin)
    }
    override func makeKeyAndOrderFront(_ sender: Any?) {
        guard !suppressesOrdering else { return }
        super.makeKeyAndOrderFront(sender)
    }
    override func makeKey() {
        guard !suppressesOrdering else { return }
        super.makeKey()
    }
    override func deminiaturize(_ sender: Any?) {
        guard !suppressesOrdering else { return }
        super.deminiaturize(sender)
    }
    /// Activates the app for a panel. Settings stays where the gesture found it:
    /// hidden if the person was in another app, and put back only when that panel closes
    /// and the gesture started here.
    static func activateForOverlay() {
        let window = current
        if window?.suppressesOrdering != true {
            window?.restoreAfterPanel = window?.isKeyWindow == true
            window?.suppressesOrdering = true
        }
        window?.orderOut(nil)
        NSApp.activate()
        window?.orderOut(nil)
    }
    static func allowOrdering() {
        current?.suppressesOrdering = false
        current?.restoreAfterPanel = false
    }
    func restoreIfPanelStartedHere() {
        let restore = restoreAfterPanel
        restoreAfterPanel = false
        guard restore else { return }
        suppressesOrdering = false
        makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class HubCoordinator: ObservableObject {
    enum ActiveService: Hashable {
        case catalog, dock, windows, focusMode, workbenches, shelf, capture, archives, files, recorder, mouse, snap, titlebarZoom, recordingUI, systemDock
    }

    let state: HubState
    let permissions: PermissionCenter
    private let onboardingPermissions: any OnboardingPermissionProviding

    init(directory: URL? = BenchConfig.dataDirectory,
         permissions: (any OnboardingPermissionProviding)? = nil) {
        self.state = HubState(directory: directory)
        if let concrete = permissions as? PermissionCenter {
            self.permissions = concrete
            self.onboardingPermissions = concrete
        } else {
            self.permissions = PermissionCenter.shared
            self.onboardingPermissions = permissions ?? PermissionCenter.shared
        }
    }

    lazy var catalog = ApplicationCatalog(state: state)
    lazy var windows = WindowService(state: state)
    let launches = AppLaunchMonitor()
    lazy var capture = CaptureService(state: state)
    lazy var recorder = ScreenRecorder(state: state)
    lazy var files = FileService(state: state)
    private var _archives: ArchiveService?
    var archives: ArchiveService {
        if let existing = _archives { return existing }
        let service = ArchiveService(state: state)
        _archives = service
        activatedServices.insert(.archives)
        return service
    }
    var hasCreatedArchiveService: Bool { _archives != nil }

    private var _updater: UpdateService?
    private let updateWindow = UpdateWindowController()
    /// Fault-isolated, lazily created online updater. When the update channel is closed
    /// (development preview) or automatic checking is disabled, launching Wisp never
    /// instantiates Sparkle or performs any network activity.
    var updater: UpdateService {
        if let existing = _updater { return existing }
        let service = UpdateService(state: state)
        service.activeInstallBlockers = { [weak self] in
            self?.activeUpdateInstallBlockers() ?? []
        }
        service.presentUpdateWindow = { [weak self] activate in
            self?.showUpdateWindow(activate: activate)
        }
        _updater = service
        return service
    }
    var hasCreatedUpdater: Bool { _updater != nil }

    func showUpdateWindow(activate: Bool = true) {
        updateWindow.show(service: updater, state: state, activate: activate)
    }

    func checkForUpdatesFromMenu() {
        guard !isFirstRunOnboardingActive else {
            presentOnboardingWindow()
            return
        }
        updater.checkForUpdatesManually(presentWindow: true)
    }

    /// Reports all active Wisp operations that must prevent an immediate update restart
    /// without lazily instantiating any disabled or unused service.
    func activeUpdateInstallBlockers() -> [UpdateInstallBlocker] {
        var blockers: [UpdateInstallBlocker] = []
        if state.recording || state.recordingBusy {
            blockers.append(.recording)
        }
        if activatedServices.contains(.capture) {
            if capture.longCapture.isRunning {
                blockers.append(.longCapture)
            }
            if capture.busy || !capture.visibleEditorWindows.isEmpty {
                blockers.append(.captureEditing)
            }
            if !capture.ocrResultTitles.isEmpty {
                blockers.append(.ocrOrTranslation)
            }
        }
        if let existingArchives = _archives, existingArchives.busy {
            blockers.append(.archiveOperation)
        }
        if activatedServices.contains(.files), files.busy {
            blockers.append(.fileTransfer)
        }
        let workbenchActive = activatedServices.contains(.workbenches) && workbenches.state != .idle
        let focusActive = activatedServices.contains(.focusMode) && focusMode.isEngaged
        if workbenchActive || focusActive {
            blockers.append(.workbenchOrFocus)
        }
        if onboardingSession != nil || state.onboardingPending || state.isCommittingOnboarding {
            blockers.append(.onboarding)
        }
        if state.preferencesSaveError != nil || state.isCommittingOnboarding {
            blockers.append(.savingPreferences)
        }
        return blockers
    }

    func installUpdaterForTesting(_ service: UpdateService) {
        _updater = service
    }
    lazy var mouse = MouseService()
    lazy var dock = DockController(coordinator: self)
    lazy var acceptance = AcceptanceRunner(coordinator: self)
    lazy var systemDockImporter = SystemDockImportController(state: state)
    lazy var snap = SnapService(state: state, windows: windows)
    lazy var workbenches = WorkbenchService(state: state, windows: windows)
    lazy var focusMode = FocusModeEngine(state: state, scope: BenchConfig.focusScope)
    lazy var titlebarZoom = TitlebarZoomService(state: state, workArea: { [weak self] point in self?.dock.workArea(atQuartz: point) })
    lazy var shelf = ShelfService(state: state)
    lazy var shelfPanel = ShelfPanel(service: shelf, state: state)
    lazy var recordingHUD = RecordingHUD(state: state, recorder: recorder)
    lazy var recordingRange = RecordingRangeFrame(state: state, recorder: recorder)
    private let hotkeys = HotkeyService()
    /// True while the switcher panel owns the keyboard. The global hotkey is unregistered
    /// for that time: `RegisterEventHotKey` reports one press per keystroke and swallows the
    /// auto-repeat, so holding the modifier and leaning on the key moved the selection once.
    private var hotkeysSuspended = false
    private let systemDockQueue = DispatchQueue(label: "dev.local.DesktopHub.systemDock", qos: .utility)
    private lazy var systemDock = SystemDockVisibility(backupURL: state.directory.appendingPathComponent("system-dock-original.json"))
    private var mainWindow: NSWindow?
    private var launcher: NSWindow?
    private let launcherCorner = LauncherHotCorner()
    private let launcherPinch = LauncherPinchService()
    private var switcher: NSWindow?
    private(set) var switcherModel: SwitcherModel?
    private var switcherRefreshTask: Task<Void, Never>?
    private var switcherGeneration: UInt64 = 0
    private var switcherOriginApp: String?
    private var statusItem: NSStatusItem?
    private var subscriptions: Set<AnyCancellable> = []
    private var observer: NSObjectProtocol?
    @Published var route: HubRoute = .overview
    /// Navigation history for macOS System Settings style Back / Forward toolbar controls.
    @Published private(set) var routeHistory: [HubRoute] = [.overview]
    @Published private(set) var routeHistoryIndex: Int = 0
    var canGoBack: Bool { routeHistoryIndex > 0 }
    var canGoForward: Bool { routeHistoryIndex + 1 < routeHistory.count }
    func goBack() {
        guard canGoBack else { return }
        routeHistoryIndex -= 1
        let target = routeHistory[routeHistoryIndex]
        route = target
        if target == .permissions { permissions.refresh() }
    }
    func goForward() {
        guard canGoForward else { return }
        routeHistoryIndex += 1
        let target = routeHistory[routeHistoryIndex]
        route = target
        if target == .permissions { permissions.refresh() }
    }
    private func recordRoute(_ value: HubRoute) {
        if routeHistory.indices.contains(routeHistoryIndex), routeHistory[routeHistoryIndex] == value { return }
        if routeHistoryIndex + 1 < routeHistory.count {
            routeHistory.removeSubrange((routeHistoryIndex + 1)..<routeHistory.count)
        }
        routeHistory.append(value)
        if routeHistory.count > 40 {
            routeHistory.removeFirst(routeHistory.count - 40)
        }
        routeHistoryIndex = routeHistory.count - 1
    }
    /// Text in the settings sidebar's search field.
    @Published var settingsQuery = ""
    /// Last page opened per module, so switching away and back returns to where you were.
    @Published private(set) var subpages: [HubModule: String] = [:]
    func pageID(for module: HubModule) -> String {
        subpages[module] ?? SettingsCatalog.pages(for: module).first?.id ?? ""
    }
    func selectPage(_ page: String, in module: HubModule) {
        subpages[module] = page
        if route != .module(module) { showMain(module: module) }
    }

    /// A request to bring one group of the open page into view.
    ///
    /// The token makes the request unique: searching for the same word twice, or asking to go
    /// to the group you are already on, must scroll again instead of being a no-op.
    struct Reveal: Equatable {
        let group: SettingsGroupID
        let token: Int
    }
    @Published private(set) var reveal: Reveal?
    private var revealToken = 0

    /// Opens a group: records it as the module's page so the keyboard steps on from it, opens
    /// the module when needed, then asks the page to scroll there and light the heading.
    func reveal(_ group: String, in module: HubModule) {
        subpages[module] = group
        if route != .module(module) { showMain(module: module) }
        revealToken += 1
        reveal = Reveal(group: SettingsGroupID(module: module, group: group), token: revealToken)
    }
    private var appliedPreferences: HubPreferences?
    @Published private(set) var onboardingSession: OnboardingSession?
    private(set) var configureCallCount = 0
    private(set) var activatedServices: Set<ActiveService> = []
    private(set) var monitoredPermissionKinds: Set<OnboardingPermissionKind> = []
    private var postLaunchServicesStarted = false
    private var focusSubscriptionsWired = false
    private var workbenchSubscriptionsWired = false
    private var didStart = false
    private var stopped = false
    private var windowBootstrapTask: Task<Void, Never>?
    var isFirstRunOnboardingActive: Bool { state.onboardingPending }
    var selectedModule: HubModule? { if case .module(let module) = route { return module }; return nil }
    var showingPermissions: Bool { route == .permissions }
    var showingShortcuts: Bool { route == .shortcuts }

    private func hasWorkbenchRecoveryRecordFile() -> Bool {
        FileManager.default.fileExists(atPath: state.directory.appendingPathComponent(RecoveryRecordFiles.workbench).path)
    }

    private func hasFocusRecoveryRecordFile() -> Bool {
        FileManager.default.fileExists(atPath: state.directory.appendingPathComponent(RecoveryRecordFiles.focusMode).path)
    }

    private func hasRecoveryRecordFiles() -> Bool {
        hasWorkbenchRecoveryRecordFile() || hasFocusRecoveryRecordFile()
    }

    func start(presentWindow: Bool = true) {
        guard !didStart else { return }
        didStart = true
        let launchStarted = CFAbsoluteTimeGetCurrent()
        // Fault injection for the recovery acceptance. Empty in a normal launch; it has
        // to be armed before the services are created, because their records are read (and
        // the workbench one is written) during initialisation.
        let blocked = BenchConfig.blockedRecoveryWrites
        if !blocked.isEmpty { RecoveryFaultInjection.shared.block(blocked) }
        state.preferencesChanged = { [weak self] value in self?.configure(value) }
        state.requestPermissions = { [weak self] in self?.showPermissions() }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let mark = NSImage(named: "WispTemplate") ?? NSImage(systemSymbolName: "wind", accessibilityDescription: nil)
        mark?.isTemplate = true
        mark?.accessibilityDescription = "Wisp"
        statusItem?.button?.image = mark
        hotkeys.action = { [weak self] action in self?.performShortcut(action, viaHotkey: true) }

        if isFirstRunOnboardingActive {
            state.onboardingBlocksPersistence = true
            // First-run onboarding: do NOT start business modules, global hotkeys, window
            // enumeration, permission probes, or switcher prewarm until user confirms.
            let draft = state.onboardingDraft ?? OnboardingDraft(
                step: .chooseModules,
                enabled: OnboardingPermissionPlanner.recommendedModules,
                language: state.preferences.language
            )
            onboardingSession = makeOnboardingSession(isFirstRun: true, draft: draft)
            rebuildMenu()
            acceptance.startIfRequested()
            if presentWindow { presentOnboardingWindow() }
            PerfLog.since(launchStarted, "startup.onboarding.ready", "step=\(draft.step.rawValue) selected=\(draft.enabled.count)")
            return
        }

        if state.preferencesLoadFailed {
            // Corrupted preferences protection: do NOT auto-start default business modules,
            // hotkeys, or system changes while original preferences.json is unreadable.
            rebuildMenu()
            if presentWindow { showMain() }
            PerfLog.since(launchStarted, "startup.protected.ready", "corrupted=1")
            return
        }

        // Acceptance-only: the preview measurement needs thumbnails on. Guarded by the
        // throwaway data directory so a normal launch can never be switched into it.
        if BenchConfig.dataDirectory != nil, BenchConfig.flag("DESKTOPHUB_ACCEPT_PREVIEWS") != nil {
            state.update { $0.previews = true }
        }
        configure(state.preferences)
        startNormalServicesIfNeeded()

        // Resume an in-progress Settings re-run draft (e.g. after restarting for permissions)
        // without touching the existing committed preferences.json.
        if let rerun = state.rerunDraft {
            onboardingSession = makeOnboardingSession(
                isFirstRun: false,
                draft: rerun.onboardingDraft,
                initialEnabled: rerun.initialEnabled,
                initialLanguage: rerun.initialLanguage
            )
            rebuildMenu()
            acceptance.startIfRequested()
            if presentWindow { presentOnboardingWindow() }
            PerfLog.since(launchStarted, "startup.normal.ready", "enabled=\(state.preferences.enabled.count) resumedRerun=1")
            return
        }

        // Started outside the module guard: the bar module can be switched off, and the only
        // way to measure the bar is to let the harness enable it for the duration of the run.
        acceptance.startIfRequested()
        // Opening Wisp opens its settings; Launchpad is an explicit action.
        // Wallpaper and the full icon catalog stay unloaded until that surface is shown.
        if presentWindow { showMain() }
        PerfLog.since(launchStarted, "startup.normal.ready", "enabled=\(state.preferences.enabled.count)")
    }

    private func startNormalServicesIfNeeded() {
        guard !postLaunchServicesStarted else { return }
        postLaunchServicesStarted = true
        state.$recording.combineLatest(state.$recordingBusy).sink { [weak self] _, _ in DispatchQueue.main.async { self?.rebuildMenu() } }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).sink { [weak self] _ in
            guard let self, !self.isFirstRunOnboardingActive, !self.state.preferences.enabled.isEmpty,
                  self.state.shortcutConflicts.contains(where: { $0.kind == .taken }) else { return }
            self.state.shortcutConflicts = self.hotkeys.configure(self.state.preferences)
            PerfLog.mark("hotkeys.recover", "remaining=\(self.state.shortcutConflicts.count)")
        }.store(in: &subscriptions)
        state.$recording.removeDuplicates().dropFirst().sink { [weak self] recording in
            Task { @MainActor in
                guard let self else { return }
                if recording {
                    self.activatedServices.insert(.recordingUI)
                    self.recordingHUD.show()
                    self.recordingRange.show()
                } else if self.activatedServices.contains(.recordingUI) {
                    self.recordingHUD.hide()
                    self.recordingRange.hide()
                }
            }
        }.store(in: &subscriptions)
        permissions.$accessibility.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.stopped, !self.isFirstRunOnboardingActive, !self.state.preferencesLoadFailed else { return }
                let p = self.state.preferences
                if p.enabled.contains(.mouse) || self.activatedServices.contains(.mouse) {
                    if p.enabled.contains(.mouse) { self.activatedServices.insert(.mouse) }
                    self.mouse.configure(p)
                }
                if p.enabled.contains(.layout) || self.activatedServices.contains(.snap) {
                    if p.enabled.contains(.layout) { self.activatedServices.insert(.snap) }
                    self.snap.configure(p)
                }
                if p.enabled.contains(.layout) || self.activatedServices.contains(.titlebarZoom) {
                    if p.enabled.contains(.layout) { self.activatedServices.insert(.titlebarZoom) }
                    self.titlebarZoom.configure(p)
                }
                if p.enabled.contains(.launcher) {
                    self.configureLauncherPinch()
                }
            }
        }.store(in: &subscriptions)

        syncOnDemandPermissionsAndBackgroundWork(for: state.preferences)
        if state.preferences.autoCheckUpdates,
           UpdateChannelConfiguration.resolve().isChannelOpen {
            updater.startIfEligible()
        }
    }

    private func wireFocusSubscriptionsIfNeeded() {
        guard !focusSubscriptionsWired else { return }
        focusSubscriptionsWired = true
        activatedServices.insert(.focusMode)
        focusMode.$state.sink { [weak self] _ in DispatchQueue.main.async { self?.rebuildMenu() } }.store(in: &subscriptions)
        focusMode.$unresolvedCount.sink { [weak self] _ in DispatchQueue.main.async { self?.rebuildMenu() } }.store(in: &subscriptions)
    }

    private func wireWorkbenchSubscriptionsIfNeeded() {
        guard !workbenchSubscriptionsWired else { return }
        workbenchSubscriptionsWired = true
        activatedServices.insert(.workbenches)
        workbenches.$workbenches.sink { [weak self] _ in DispatchQueue.main.async { self?.rebuildMenu() } }.store(in: &subscriptions)
        workbenches.$state.sink { [weak self] _ in DispatchQueue.main.async { self?.rebuildMenu() } }.store(in: &subscriptions)
    }

    private func wireSwitcherSubscriptionsIfNeeded() {
        wireFocusSubscriptionsIfNeeded()
        wireWorkbenchSubscriptionsIfNeeded()
    }

    private func syncOnDemandPermissionsAndBackgroundWork(for p: HubPreferences) {
        let neededKinds = OnboardingPermissionPlanner.relevantPermissionKinds(for: p)
        monitoredPermissionKinds = neededKinds
        permissions.updateAutomaticMonitoring(kinds: neededKinds, triggerInitialCheck: !neededKinds.isEmpty)

        if !neededKinds.isEmpty {
            let logKinds = neededKinds
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.permissions.awaitCheck(kinds: logKinds)
                PerfLog.mark("permissions", "kinds=\(logKinds.map(\.rawValue).sorted().joined(separator: ",")) accessibility=\(self.permissions.accessibility) screen=\(self.permissions.screen) fullDisk=\(self.permissions.fullDisk) microphone=\(self.permissions.microphone.rawValue) checked=\(self.permissions.checkedAt != nil)")
            }
        }

        let needsWindows = !p.enabled.isDisjoint(with: [.dock, .switcher, .layout])
        let hasWorkbenchRecord = hasWorkbenchRecoveryRecordFile()
        let hasFocusRecord = hasFocusRecoveryRecordFile()

        if p.enabled.contains(.switcher) {
            wireSwitcherSubscriptionsIfNeeded()
        } else {
            if hasFocusRecord { wireFocusSubscriptionsIfNeeded() }
            if hasWorkbenchRecord { wireWorkbenchSubscriptionsIfNeeded() }
        }

        windowBootstrapTask?.cancel()
        windowBootstrapTask = nil

        guard needsWindows || hasWorkbenchRecord else { return }
        activatedServices.insert(.windows)
        let refreshDelay = BenchConfig.number("DESKTOPHUB_BENCH_REFRESH_DELAY_MS") ?? 0
        windowBootstrapTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if refreshDelay > 0 {
                try? await Task.sleep(for: .milliseconds(Int(refreshDelay)))
            }
            guard !Task.isCancelled, !self.stopped, !self.isFirstRunOnboardingActive else { return }
            await self.windows.refresh()
            guard !Task.isCancelled, !self.stopped else { return }
            if self.activatedServices.contains(.workbenches) || self.hasWorkbenchRecoveryRecordFile() {
                self.workbenches.recoverIfNeeded()
            }
            guard self.state.enabled(.switcher) else { return }
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, self.state.enabled(.switcher) else { return }
            if BenchConfig.flag("DESKTOPHUB_BENCH_NO_PREWARM") == nil { self.prewarmSwitcher() }
        }
    }

    private func makeOnboardingSession(
        isFirstRun: Bool,
        draft: OnboardingDraft,
        initialEnabled: Set<HubModule>? = nil,
        initialLanguage: String? = nil
    ) -> OnboardingSession {
        let context = isFirstRun ? OnboardingPermissionContext() : OnboardingPermissionContext(preferences: state.preferences)
        return OnboardingSession(
            isFirstRun: isFirstRun,
            draft: draft,
            initialEnabled: initialEnabled,
            initialLanguage: initialLanguage,
            permissionContext: context,
            permissions: onboardingPermissions,
            draftErrorPublisher: state.$draftSaveError.eraseToAnyPublisher(),
            onDraftChanged: { [weak self] updated, initEnabled, initLang, firstRun in
                guard let self else { return }
                if firstRun {
                    self.state.saveOnboardingDraft(updated)
                } else {
                    let rerun = OnboardingRerunDraft(
                        step: updated.step,
                        enabled: updated.enabled,
                        language: updated.language,
                        initialEnabled: initEnabled,
                        initialLanguage: initLang
                    )
                    self.state.saveRerunDraft(rerun)
                }
            },
            onFlushDraft: { [weak self] updated, initEnabled, initLang, firstRun in
                guard let self else { return }
                if firstRun {
                    try await self.state.flushOnboardingDraftNow(updated)
                } else {
                    let rerun = OnboardingRerunDraft(
                        step: updated.step,
                        enabled: updated.enabled,
                        language: updated.language,
                        initialEnabled: initEnabled,
                        initialLanguage: initLang
                    )
                    try await self.state.flushRerunDraftNow(rerun)
                }
            },
            onCommit: { [weak self] finalDraft, initEnabled, initLang, firstRun in
                guard let self else { return }
                let merged: HubPreferences
                if firstRun {
                    merged = OnboardingStorage.mergedFirstRun(draft: finalDraft, base: self.state.preferences)
                } else {
                    merged = OnboardingStorage.mergedRerun(
                        draft: finalDraft,
                        initialEnabled: initEnabled,
                        initialLanguage: initLang,
                        latest: self.state.preferences
                    )
                }
                try await self.state.commitOnboarding(merged)
                self.onboardingSession = nil
                self.startNormalServicesIfNeeded()
                self.rebuildMenu()
                if self.mainWindow != nil {
                    self.present(.overview)
                } else {
                    self.route = .overview
                    self.recordRoute(.overview)
                }
            },
            onBackupAndCommit: { [weak self] finalDraft, _, _, _ in
                guard let self else { return }
                let merged = OnboardingStorage.mergedFirstRun(draft: finalDraft, base: HubPreferences())
                _ = try await self.state.backupCorruptedPreferencesAndRecover(with: merged)
                self.onboardingSession = nil
                self.startNormalServicesIfNeeded()
                self.rebuildMenu()
                if self.mainWindow != nil {
                    self.present(.overview)
                } else {
                    self.route = .overview
                    self.recordRoute(.overview)
                }
            },
            onRevealPreferences: { [weak self] in
                self?.state.revealPreferencesInFinder()
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.state.clearRerunDraft()
                self.onboardingSession = nil
                self.rebuildMenu()
                if self.mainWindow != nil {
                    self.present(.overview)
                }
            }
        )
    }

    func startRerunOnboarding(presentWindow: Bool = true) {
        if isFirstRunOnboardingActive {
            if presentWindow { presentOnboardingWindow() }
            return
        }
        if onboardingSession == nil {
            let draft = OnboardingDraft(
                step: .chooseModules,
                enabled: state.preferences.enabled,
                language: state.preferences.language
            )
            onboardingSession = makeOnboardingSession(isFirstRun: false, draft: draft)
        }
        if presentWindow { presentOnboardingWindow() }
    }

    /// Safe recovery action from Settings Overview when `preferences.json` was unreadable:
    /// verifies a timestamped backup copy first, applies clean preferences, and initializes
    /// normal services cleanly.
    @discardableResult
    func recoverCorruptedPreferences(with replacement: HubPreferences? = nil) async throws -> URL {
        let backupURL = try await state.backupCorruptedPreferencesAndRecover(with: replacement)
        startNormalServicesIfNeeded()
        rebuildMenu()
        return backupURL
    }

    private func ensureMainWindow() {
        guard mainWindow == nil else { return }
        // Native macOS 26/27 Liquid Glass settings window: NSHostingController bridges
        // SwiftUI NavigationSplitView and `.toolbar` directly to NSWindow's unified
        // toolbar and floating glass sidebar.
        let controller = NSHostingController(rootView: MainWindowRootView(coordinator: self, state: state))
        let window = HubSettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 1020, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        HubSettingsWindow.current = window
        window.title = "Wisp"
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        window.minSize = NSSize(width: 620, height: 440)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1020, height: 720))
        window.center()
        mainWindow = window
    }

    func presentOnboardingWindow() {
        launcher?.orderOut(nil)
        ensureMainWindow()
        mainWindow?.title = "Wisp"
        HubSettingsWindow.allowOrdering()
        mainWindow?.makeKeyAndOrderFront(nil); NSApp.activate()
    }

    private func configure(_ p: HubPreferences) {
        configureCallCount += 1
        let previous = appliedPreferences
        appliedPreferences = p
        // Wheel tuning does not change permissions, layout or service lifetimes.
        if var prior = previous,
           prior.scrollSpeed != p.scrollSpeed || prior.scrollDuration != p.scrollDuration {
            prior.scrollSpeed = p.scrollSpeed
            prior.scrollDuration = p.scrollDuration
            if prior == p {
                if activatedServices.contains(.mouse) { mouse.configure(p) }
                return
            }
        }
        LiquidGlassAppearance.shared.update(preference: p.liquidGlassStyle, frost: p.dockGlassFrost)

        // System Dock visibility: only touch if actually hiding, or if restoring a previously hidden state.
        let hideSystemDock = p.enabled.contains(.dock) && p.hidesSystemDock
        let prevHideSystemDock = previous.map { $0.enabled.contains(.dock) && $0.hidesSystemDock } ?? false
        let hasDockBackup = FileManager.default.fileExists(atPath: state.directory.appendingPathComponent("system-dock-original.json").path)
        if hideSystemDock || prevHideSystemDock || (previous == nil && hasDockBackup) {
            activatedServices.insert(.systemDock)
            let service = systemDock
            systemDockQueue.async { [weak self] in
                do {
                    try service.setHidden(hideSystemDock)
                    Task { @MainActor [weak self] in
                        if self?.activatedServices.contains(.dock) == true {
                            self?.dock.noteSystemDockChanged()
                        }
                    }
                } catch {
                    let detail = error.localizedDescription
                    Task { @MainActor [weak self] in
                        self?.state.notice = self?.state.text("无法更新系统 Dock 设置：", "Could not update system Dock settings: ").appending(detail)
                    }
                }
            }
        }

        // Application catalog: only instantiate/run when Dock or Launchpad is active.
        if !p.enabled.isDisjoint(with: [.dock, .launcher]) {
            activatedServices.insert(.catalog)
            catalog.start()
        } else if activatedServices.remove(.catalog) != nil {
            catalog.stop()
        }

        // Dock bar
        if p.enabled.contains(.dock) {
            activatedServices.insert(.dock)
            dock.start()
            dock.applyPreferences()
            systemDockImporter.isInteracting = { [weak self] in self?.dock.model.draggingID != nil }
            systemDockImporter.initializeIfNeeded()
            if p.dockMirrorsSystemDock { systemDockImporter.startMirroring() }
            else { systemDockImporter.stopMirroring() }
        } else if activatedServices.remove(.dock) != nil {
            dock.stop()
            systemDockImporter.stop()
        }

        // Launchpad
        if p.enabled.contains(.launcher) {
            launcherCorner.configure(p.launcher, enabled: true) { [weak self] in self?.showLauncher() }
            configureLauncherPinch()
            if previous?.launcher.windowed != p.launcher.windowed { launcher?.orderOut(nil) }
        } else {
            launcher?.close(); launcher = nil
            launcherCorner.stop()
            launcherPinch.stop()
            if state.launcherGestureReady { state.launcherGestureReady = false }
        }

        // Switcher, Focus Mode, Workbenches
        if p.enabled.contains(.switcher) {
            wireSwitcherSubscriptionsIfNeeded()
        } else {
            if activatedServices.contains(.focusMode) { focusMode.suspendForModuleClose() }
            if activatedServices.contains(.workbenches) { workbenches.suspendForModuleClose() }
            if activatedServices.contains(.windows) { windows.cancelFrameOperations() }
            dismissSwitcher(); switcher?.close(); switcher = nil; switcherModel = nil
        }

        // Shelf
        if p.enabled.contains(.shelf) {
            activatedServices.insert(.shelf)
        } else if activatedServices.remove(.shelf) != nil {
            shelfPanel.hide()
        }

        // Shared WindowService
        if p.enabled.isDisjoint(with: [.dock, .switcher, .layout]) {
            windowBootstrapTask?.cancel()
            windowBootstrapTask = nil
            if activatedServices.remove(.windows) != nil {
                windows.clearPreviews()
                windows.stop()
            }
        } else {
            activatedServices.insert(.windows)
            if !p.previews && (previous == nil || previous?.previews == true) {
                windows.clearPreviews()
            }
        }

        // Capture
        if p.enabled.contains(.capture) {
            activatedServices.insert(.capture)
        } else if activatedServices.remove(.capture) != nil {
            capture.cancelPendingCapture()
        }

        // Recorder
        if p.enabled.contains(.recorder) {
            activatedServices.insert(.recorder)
        } else if activatedServices.remove(.recorder) != nil {
            recorder.cancelForModuleDisable()
            if activatedServices.remove(.recordingUI) != nil {
                recordingHUD.hide()
                recordingRange.hide()
            }
        }

        // Files & Finder Extension (never start/broadcast when module was never enabled!)
        if p.enabled.contains(.files) {
            if previous == nil || previous?.enabled.contains(.files) != true || previous?.language != p.language || previous?.fileTemplates != p.fileTemplates {
                activatedServices.insert(.files)
                files.start()
                files.broadcast()
            }
        } else {
            if let existingArchives = _archives {
                existingArchives.cancel()
            }
            activatedServices.remove(.archives)
            if activatedServices.remove(.files) != nil {
                files.stop()
                files.broadcast()
            }
        }

        // Mouse scrolling
        if p.enabled.contains(.mouse) {
            activatedServices.insert(.mouse)
            mouse.failure = { [weak self] message in self?.state.notice = message }
            mouse.configure(p)
        } else if activatedServices.remove(.mouse) != nil {
            mouse.stop()
        }

        // Layout (Snap & Titlebar Zoom)
        if p.enabled.contains(.layout) {
            activatedServices.insert(.snap)
            activatedServices.insert(.titlebarZoom)
            snap.configure(p)
            titlebarZoom.configure(p)
        } else {
            if activatedServices.remove(.snap) != nil { snap.stop() }
            if activatedServices.remove(.titlebarZoom) != nil { titlebarZoom.stop() }
        }

        // Global hotkeys: release completely when all modules are disabled.
        if p.enabled.isEmpty {
            hotkeys.stop()
            state.shortcutConflicts = []
        } else if previous == nil || previous?.enabled != p.enabled || previous?.shortcuts != p.shortcuts {
            state.shortcutConflicts = hotkeys.configure(p)
            if !state.shortcutConflicts.isEmpty {
                PerfLog.mark("hotkeys.conflict", state.shortcutConflicts.map { "\($0.kind.rawValue):\($0.action.rawValue)" }.joined(separator: ","))
            }
            if state.shortcutConflicts.contains(where: { $0.kind == .taken }) {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1.5))
                    guard let self, !self.state.preferences.enabled.isEmpty,
                          self.state.shortcutConflicts.contains(where: { $0.kind == .taken }) else { return }
                    self.state.shortcutConflicts = self.hotkeys.configure(self.state.preferences)
                    PerfLog.mark("hotkeys.retry", "remaining=\(self.state.shortcutConflicts.count)")
                }
            }
        }

        // Update on-demand permissions & background tasks whenever module set or relevant flags change.
        if postLaunchServicesStarted {
            let prevKinds = previous.map { OnboardingPermissionPlanner.relevantPermissionKinds(for: $0) }
            let nextKinds = OnboardingPermissionPlanner.relevantPermissionKinds(for: p)
            let prevNeedsWindows = previous.map { !$0.enabled.isDisjoint(with: [.dock, .switcher, .layout]) } ?? false
            let nextNeedsWindows = !p.enabled.isDisjoint(with: [.dock, .switcher, .layout])
            if prevKinds != nextKinds || prevNeedsWindows != nextNeedsWindows || (previous?.enabled.contains(.switcher) != p.enabled.contains(.switcher)) {
                syncOnDemandPermissionsAndBackgroundWork(for: p)
            }
        }

        mainWindow?.title = "Wisp"
        if previous == nil || previous?.enabled != p.enabled || previous?.language != p.language || previous?.shortcuts != p.shortcuts { rebuildMenu() }
    }
    func showMain(module: HubModule? = nil) {
        if isFirstRunOnboardingActive || (onboardingSession != nil && module == nil) {
            presentOnboardingWindow()
            return
        }
        present(module.map { .module($0) } ?? .overview)
    }
    func showSettings(module: HubModule) {
        if isFirstRunOnboardingActive { presentOnboardingWindow(); return }
        present(.module(module))
    }
    var switcherIsKey: Bool { switcher?.isKeyWindow ?? false }
    /// Acceptance-only: the launcher panel is private to the coordinator.
    var launcherIsVisible: Bool { launcher?.isVisible ?? false }
    var launcherIsKey: Bool { launcher?.isKeyWindow ?? false }
    var switcherFrame: CGRect { switcher?.frame ?? .zero }
    /// Read-only snapshot for acceptance runs. Never used by the product UI.
    var switcherSnapshot: (visible: Bool, count: Int, selected: String?, session: UInt64, pinned: Bool,
                           query: String, cardFrames: [String: CGRect], closeHint: String?) {
        ((switcher?.isVisible ?? false) && (switcher?.alphaValue ?? 0) > 0.5, switcherModel?.items.count ?? 0, switcherModel?.selected?.id,
         switcherModel?.session ?? 0, switcherModel?.inputPinned ?? false, switcherModel?.query ?? "",
         switcherModel?.cardFrames ?? [:], switcherModel?.closeHint)
    }
    /// Acceptance only: aims the selection at a known window so ⌘W acts on it.
    func selectSwitcherCardForAcceptance(_ id: String) { switcherModel?.select(id: id) }
    /// Acceptance only: the number a posted key event has to carry to reach the panel.
    var switcherWindowNumberForAcceptance: Int { switcher?.windowNumber ?? 0 }
    /// Acceptance only: activation is asynchronous, so a synthetic key posted while the
    /// panel is visible but not yet key goes to whichever app still owns the keyboard.
    func focusSwitcherForAcceptance() {
        guard let switcher else { return }
        HubSettingsWindow.activateForOverlay()
        if !switcher.isKeyWindow { switcher.makeKey() }
    }
    /// Acceptance only: applies the panel's own app filter, so a step can work on one
    /// application's cards without touching the desktop.
    func setSwitcherFilterForAcceptance(_ bundleID: String?) { switcherModel?.appFilter = bundleID }
    func showPermissions() {
        if isFirstRunOnboardingActive { presentOnboardingWindow(); return }
        present(.permissions); permissions.refresh()
    }
    func showShortcuts() {
        if isFirstRunOnboardingActive { presentOnboardingWindow(); return }
        present(.shortcuts)
    }
    func select(_ value: HubRoute) {
        if isFirstRunOnboardingActive { presentOnboardingWindow(); return }
        switch value {
        case .permissions: showPermissions()
        case .shortcuts: showShortcuts()
        case .module(let module): showMain(module: module)
        case .overview: showMain()
        }
    }
    private func present(_ value: HubRoute) {
        if isFirstRunOnboardingActive { presentOnboardingWindow(); return }
        launcher?.orderOut(nil)
        route = value
        recordRoute(value)
        ensureMainWindow()
        HubSettingsWindow.allowOrdering()
        mainWindow?.makeKeyAndOrderFront(nil); NSApp.activate()
    }
    /// The real Launchpad covers the menu bar and the Dock. A `.floating` panel
    /// sits below both, so it has to be raised above the menu bar to do the same;
    /// the setting turns that off for people who want the Dock to stay visible.
    private func configureLauncherPinch() {
        let mode = state.enabled(.launcher) ? state.preferences.launcher.pinch : "off"
        launcherPinch.configure(mode: mode, trusted: permissions.accessibility, action: { [weak self] action in
            guard let self else { return }
            switch action {
            case .open: if self.launcher?.isVisible != true { self.showLauncher() }
            case .close: self.launcher?.orderOut(nil)
            }
        }, status: { [weak self] ready in
            guard let self, self.state.launcherGestureReady != ready else { return }; self.state.launcherGestureReady = ready
        })
    }
    private var launcherLevel: NSWindow.Level {
        if state.preferences.launcher.windowed { return .normal }
        return state.preferences.launcherCoversSystemUI ? NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1) : .floating
    }
    private func launcherScreen() -> NSScreen {
        let screens = NSScreen.screens
        switch state.preferences.launcher.screen {
        case "main": return screens.first ?? NSScreen.main!
        case "dock":
            if let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier,
               let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
               let bounds = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.dockWindow)) })?[kCGWindowBounds as String] as? NSDictionary,
               let quartz = CGRect(dictionaryRepresentation: bounds) {
                let frame = ScreenCoordinates.flip(quartz, primaryHeight: screens.first?.frame.height ?? 0)
                if let screen = screens.max(by: { a, b in
                    let x = a.frame.intersection(frame), y = b.frame.intersection(frame)
                    return max(0, x.width) * max(0, x.height) < max(0, y.width) * max(0, y.height)
                }) { return screen }
            }
            return screens.first ?? NSScreen.main!
        case "active":
            if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
               let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
               let bounds = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 })?[kCGWindowBounds as String] as? NSDictionary,
               let frame = CGRect(dictionaryRepresentation: bounds) {
                let point = CGPoint(x: frame.midX, y: (screens.first?.frame.height ?? 0) - frame.midY)
                if let screen = screens.first(where: { $0.frame.contains(point) }) { return screen }
            }
            return NSScreen.main ?? screens[0]
        default: return screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
        }
    }
    private func layoutLauncher(_ window: NSWindow, on screen: NSScreen) {
        let windowed = state.preferences.launcher.windowed
        let wasWindowed = window.styleMask.contains(.titled)
        LauncherWindowPresentation.apply(to: window, windowed: windowed)
        let frame: CGRect
        if windowed {
            let area = screen.visibleFrame, size = CGSize(width: min(1120, area.width * 0.86), height: min(800, area.height * 0.86))
            if wasWindowed, area.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)), window.frame.width <= area.width, window.frame.height <= area.height {
                frame = window.frame
            } else { frame = CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height) }
            window.minSize = NSSize(width: 640, height: 480)
        } else { frame = screen.frame }
        window.title = state.text("启动台", "Launchpad"); window.titlebarAppearsTransparent = true; window.titleVisibility = .hidden
        window.hasShadow = windowed
        if window.frame != frame { window.setFrame(frame, display: false) }
        window.level = launcherLevel
    }
    func showLauncher() {
        guard !isFirstRunOnboardingActive else { presentOnboardingWindow(); return }
        guard state.enabled(.launcher) else { return }
        WallpaperCache.shared.prewarm()
        let began = CACurrentMediaTime()
        let perfStart = PerfLog.begin("launcher.show")
        if let launcher {
            if launcher.isMiniaturized { launcher.deminiaturize(nil); launcher.makeKeyAndOrderFront(nil); return }
            if launcher.isVisible {
                launcher.orderOut(nil)
                (mainWindow as? HubSettingsWindow)?.restoreIfPanelStartedHere()
                return
            }
            let screen = launcherScreen()
            layoutLauncher(launcher, on: screen)
            let elapsed = (launcher as? KeyPanel)?.launcherHiddenAt.map { Date().timeIntervalSince($0) } ?? .infinity
            let delay = state.preferences.launcher.returnHomeAfter
            NotificationCenter.default.post(name: .init("dev.local.DesktopHub.launcher.reveal"), object: launcher, userInfo: ["returnHome": delay < 0 || (delay > 0 && elapsed >= delay)])
            launcher.makeKeyAndOrderFront(nil)
            if !NSApp.isActive { HubSettingsWindow.activateForOverlay() }
            Logger(subsystem: "dev.local.DesktopHub", category: "Performance").info("launchpad reveal reused=true preparation_ms=\((CACurrentMediaTime() - began) * 1000)")
            PerfLog.since(perfStart, "launcher.show.prepared", "reused=1")
            markFirstCommit(launcher, perfStart: perfStart, reused: true)
            return
        }
        let screen = launcherScreen()
        let panel = KeyPanel(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.participatesAsMainWindow = false
        panel.animationBehavior = .none; panel.hasShadow = false
        panel.level = launcherLevel; panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.isReleasedWhenClosed = false
        layoutLauncher(panel, on: screen)
        panel.contentView = NSHostingView(rootView: LauncherView(coordinator: self, state: state, hostWindow: panel, dismiss: { [weak self] in
            self?.launcher?.orderOut(nil)
            (self?.mainWindow as? HubSettingsWindow)?.restoreIfPanelStartedHere()
        }))
        launcher = panel; panel.makeKeyAndOrderFront(nil)
        if !NSApp.isActive { HubSettingsWindow.activateForOverlay() }
        Logger(subsystem: "dev.local.DesktopHub", category: "Performance").info("launchpad reveal reused=false preparation_ms=\((CACurrentMediaTime() - began) * 1000)")
        PerfLog.since(perfStart, "launcher.show.prepared", "reused=0")
        markFirstCommit(panel, perfStart: perfStart, reused: false)
        if state.apps.isEmpty { catalog.refresh() }
    }
    /// The closest public signal to "this window's layer tree reached the render server".
    ///
    /// It replaces the old "two main-queue turns" marker, which measured nothing but the
    /// scheduler. This is still a commit marker, not photon latency: it says the first
    /// layout+display pass was flushed, not that the frame was scanned out.
    private func markFirstCommit(_ window: NSWindow, perfStart: CFAbsoluteTime, reused: Bool) {
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            PerfLog.since(perfStart, "launcher.show.commit", "reused=\(reused ? 1 : 0)")
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.commit()
    }
    /// Builds the panel and its hosting view once, off the interactive path.
    ///
    /// The cold-open measurement put 160 of the 220 ms *before* any card exists: creating
    /// the NSHostingView and laying out the chrome (search field, filter chips, footer).
    /// Isolating the per-card frame reporter, icon preparation and focus handling changed
    /// the number by less than 5 ms each, so the guess that the frame reporter was the main
    /// cost was wrong.
    ///
    /// The panel stays ordered at alpha 0. An ordered-out window ignores later display
    /// passes, so the shortcut used to show the empty shell and then the thumbnails.
    /// isPresented stays false: input starts only when the panel is actually shown.
    @discardableResult
    func prewarmSwitcher() -> Bool {
        guard !isFirstRunOnboardingActive, switcher == nil, state.enabled(.switcher), Permissions.accessibility else { return false }
        let started = CFAbsoluteTimeGetCurrent()
        let model = switcherModel ?? SwitcherModel()
        switcherModel = model
        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = SwitcherPanelFrame.centered(in: screen?.visibleFrame ?? .zero)
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        model.prepare(windows.filtered(), frontPID: front, frontWindowID: front.flatMap { windows.lastFocusedWindowID(for: $0) })
        let created = makeSwitcherPanel(model: model, frame: frame)
        created.contentView?.layoutSubtreeIfNeeded()
        created.displayIfNeeded()
        switcher = created
        parkSwitcher(created)
        PerfLog.since(started, "switcher.prewarm", "size=\(Int(frame.width))x\(Int(frame.height))")
        return true
    }

    private func makeSwitcherPanel(model: SwitcherModel, frame: NSRect) -> KeyPanel {
        let created = KeyPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        created.level = .floating
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = false
        created.isReleasedWhenClosed = false
        created.hidesOnDeactivate = false
        created.animationBehavior = .none
        created.isExcludedFromWindowsMenu = true
        created.alphaValue = 0
        created.ignoresMouseEvents = true
        created.sharingType = .none
        let host = NSHostingView(rootView: WindowSwitcherView(coordinator: self, state: state, model: model,
            hostWindow: created, dismiss: { [weak self] restore in self?.dismissSwitcher(restoreFocus: restore) }))
        // The default option resizes the window to the SwiftUI fitting size after
        // every layout, which is the panel shifting on each open.
        host.sizingOptions = []
        created.contentView = host
        return created
    }

    func showSwitcher(app: String? = nil, focusSearch: Bool = false,
                      release: ShortcutModifiers = []) {
        guard !isFirstRunOnboardingActive else { presentOnboardingWindow(); return }
        guard state.enabled(.switcher) else { return }
        guard Permissions.accessibility else { showPermissions(); return }
        if let panel = switcher, panel.alphaValue > 0.5, let model = switcherModel {
            if focusSearch { model.focusSearch() }
            else if app != model.appFilter { model.appFilter = app }
            else { model.move(NSEvent.modifierFlags.contains(.shift) ? -1 : 1) }
            return
        }
        let started = CFAbsoluteTimeGetCurrent()
        let frontApplication = NSWorkspace.shared.frontmostApplication
        let front = frontApplication?.processIdentifier
        switcherOriginApp = frontApplication?.bundleIdentifier
        let model = switcherModel ?? SwitcherModel()
        switcherModel = model
        // The modifiers that opened the panel come from the binding, not from the
        // physical keyboard: a tap short enough to release before the panel appears
        // still has to confirm, and at that moment `NSEvent.modifierFlags` is empty.
        let modifiers = NSEvent.ModifierFlags(shortcut: release).intersection([.command, .option, .control])
        let held = state.preferences.switcherConfirmOnRelease && !focusSearch ? modifiers : []
        let inventory = windows.filtered()
        let frontWindowID = front.flatMap { windows.lastFocusedWindowID(for: $0) }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens[0]
        let target = SwitcherPanelFrame.centered(in: screen.visibleFrame)
        // Resolve the list and the selection before anything is shown. Doing it after
        // orderFront is what put the previous cards on screen and then slid the new ones in.
        let warm = switcher != nil && !model.items.isEmpty
        let beforeIDs = model.items.map(\.id)
        let beforeIndex = model.index
        let prepareStart = CFAbsoluteTimeGetCurrent()
        model.prepare(inventory, frontPID: front, frontWindowID: frontWindowID, app: app, release: held, preserveCaptures: warm)
        if PerfLog.enabled { PerfLog.since(prepareStart, "switcher.model.prepare", "items=\(inventory.count) warm=\(warm ? 1 : 0)") }
        model.loading = model.items.isEmpty
        model.isPresented = true
        let panel: NSWindow
        let reusedPanel = switcher != nil
        let panelStart = CFAbsoluteTimeGetCurrent()
        if let existing = switcher {
            panel = existing
        } else {
            let created = makeSwitcherPanel(model: model, frame: target)
            switcher = created
            panel = created
        }
        if PerfLog.enabled { PerfLog.since(panelStart, "switcher.panel.build", "reused=\(reusedPanel ? 1 : 0)") }
        let placeStart = CFAbsoluteTimeGetCurrent()
        let moved = placeSwitcher(panel, target)
        if PerfLog.enabled { PerfLog.since(placeStart, "switcher.panel.place", "reused=\(reusedPanel ? 1 : 0) moved=\(moved ? 1 : 0)") }
        let contentChanged = model.index != beforeIndex || model.items.map(\.id) != beforeIDs
        // The warm panel is already painted. Laying it out again on the keystroke is
        // what held the first frame back, and it is also what made the cards jump.
        if !reusedPanel || moved || contentChanged {
            let commitStart = CFAbsoluteTimeGetCurrent()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock {
                PerfLog.since(commitStart, "switcher.commit.render", "reused=\(reusedPanel ? 1 : 0)")
                PerfLog.since(started, "switcher.first.commit", "")
            }
            let layoutStart = CFAbsoluteTimeGetCurrent()
            panel.contentView?.layoutSubtreeIfNeeded()
            if PerfLog.enabled { PerfLog.since(layoutStart, "switcher.layout", "reused=\(reusedPanel ? 1 : 0)") }
            let displayStart = CFAbsoluteTimeGetCurrent()
            panel.displayIfNeeded()
            if PerfLog.enabled { PerfLog.since(displayStart, "switcher.display", "reused=\(reusedPanel ? 1 : 0)") }
            CATransaction.commit()
        }
        // The panel is already in the window server at alpha 0. Showing it is an alpha
        // change of that buffer, flushed before activation. Activation was measured at
        // 257 ms and stays in this turn: moving it later made macOS refuse the key window.
        let frontStart = CFAbsoluteTimeGetCurrent()
        revealSwitcher(panel)
        PerfLog.since(frontStart, "switcher.panel.front", "cached=\(model.items.count)")
        PerfLog.since(started, "switcher.show.submitted", "cached=\(model.items.count) release=\(held.isEmpty ? 0 : 1) reused=\(reusedPanel ? 1 : 0) moved=\(moved ? 1 : 0) changed=\(contentChanged ? 1 : 0)")
        PerfLog.mark("switcher.open.end", "reused=\(reusedPanel ? 1 : 0) moved=\(moved ? 1 : 0)")
        let activateStart = CFAbsoluteTimeGetCurrent()
        HubSettingsWindow.activateForOverlay()
        if !panel.isKeyWindow {
            panel.animationBehavior = .none
            panel.makeKey()
        }
        PerfLog.since(activateStart, "switcher.activate", "cached=\(model.items.count)")
        // Hand the combination back to the panel while it is up, so holding the modifier
        // keeps cycling instead of reopening or being dropped.
        if !hotkeysSuspended { hotkeysSuspended = true; hotkeys.stop() }
        switcherGeneration &+= 1
        let generation = switcherGeneration
        let session = model.session
        switcherRefreshTask?.cancel()
        switcherRefreshTask = Task { [weak self] in
            guard let self else { return }
            let refreshStart = CFAbsoluteTimeGetCurrent()
            await self.windows.refresh()
            if PerfLog.enabled { PerfLog.since(refreshStart, "switcher.refresh.wall", "cached=\(model.items.count)") }
            guard !Task.isCancelled, self.switcherGeneration == generation, model.isCurrent(session),
                self.state.enabled(.switcher) else { return }
            let updateStart = CFAbsoluteTimeGetCurrent()
            model.update(self.windows.filtered()); model.loading = false
            if PerfLog.enabled { PerfLog.since(updateStart, "switcher.model.update", "windows=\(model.items.count)") }
            PerfLog.since(started, "switcher.list.ready", "windows=\(model.items.count)")
        }
    }
    /// Moves the panel only when the display or the size actually changed.
    @discardableResult
    private func placeSwitcher(_ panel: NSWindow, _ target: NSRect) -> Bool {
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        (panel.contentView as? NSHostingView<WindowSwitcherView>)?.sizingOptions = []
        guard !SwitcherPanelFrame.alreadyPlaced(panel.frame, target) else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(target, display: false, animate: false)
        CATransaction.commit()
        return true
    }
    /// Keeps the panel composited and invisible. orderOut drops later thumbnail updates,
    /// so the next shortcut would show a stale shell and then repaint it.
    private func parkSwitcher(_ panel: NSWindow) {
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.sharingType = .none
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        panel.alphaValue = 0
        if !panel.isVisible { panel.orderFrontRegardless() }
        NSAnimationContext.endGrouping()
        CATransaction.commit()
    }
    /// Puts the already-drawn panel on screen without ordering it a second time.
    private func revealSwitcher(_ panel: NSWindow) {
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.sharingType = .readOnly
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        panel.alphaValue = 1
        if !panel.isVisible { panel.orderFrontRegardless() }
        NSAnimationContext.endGrouping()
        CATransaction.commit()
        CATransaction.flush()
    }
    /// Closes one window from the switcher.
    ///
    /// The card's content leaves on the key press — the reference recording has it gone
    /// within a frame — and the particles play while the close is still in flight. The
    /// grid slot stays until the window is actually gone, so a refusal puts the same card
    /// back. A save sheet is not guessed from "still listed": only a real sheet or dialog
    /// counts, and then the panel gets out of the way so the question can be answered.
    func closeInSwitcher(_ window: HubWindow, model: SwitcherModel) {
        guard !model.closeInFlight(window.id) else { return }
        let started = CFAbsoluteTimeGetCurrent()
        let session = model.session
        PerfLog.mark("switcher.close.request", "id=\(window.id)")
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let style = state.preferences.switcherCloseAnimation
        let animate = style != "none" && !reduceMotion
        var dissolveRect: CGRect?
        if animate, style == "fragments", let card = model.cardFrames[window.id] {
            let rect = self.dissolveRect(card)
            // No card snapshot. A second copy of the thumbnail under the dust read as a
            // torn picture, and cacheDisplay of the whole card sat on the close key.
            let played = CloseDissolveOverlay.shared.play(in: rect, image: nil, above: self.switcher, reduceMotion: false)
            if played { dissolveRect = rect }
            PerfLog.since(started, "switcher.dissolve",
                          "rect=\(Int(rect.width))x\(Int(rect.height)) played=\(played ? 1 : 0)")
            if !played { PerfLog.mark("switcher.dissolve.fallback", "unavailable") }
        }
        if animate { model.beginDeparture(window.id, dissolving: dissolveRect != nil) }
        windows.close(window) { [weak self] outcome in
            guard let self, self.switcherModel === model, model.session == session else { return }
            PerfLog.since(started, "switcher.close.confirmed", "id=\(window.id) outcome=\(outcome)")
            switch outcome {
            case .closed:
                if !animate {
                    model.playExit(window.id, style: .none)
                } else if dissolveRect != nil {
                    // The dust is already on screen. Reflow now; the overlay does not
                    // follow the card, so the neighbours can move under it.
                    model.commitDeparture(window.id)
                } else {
                    model.finishFade(window.id, started: started)
                }
            case .stillOpen(let block):
                self.restoreClosePresentation(model, id: window.id, rect: dissolveRect)
                switch block {
                case .confirmation:
                    self.revealCloseConfirmation(window, fromSwitcher: true)
                case .refused:
                    model.showCloseHint(self.state.text(
                        "没能关闭 \(window.appName) 的「\(window.title)」。",
                        "Could not close “\(window.title)” in \(window.appName)."))
                }
            case .failed(let error):
                self.restoreClosePresentation(model, id: window.id, rect: dissolveRect)
                model.showCloseHint(Self.closeFailureHint(error, app: window.appName, title: window.title,
                                                          english: self.state.english))
            case .unconfirmed:
                self.restoreClosePresentation(model, id: window.id, rect: dissolveRect)
                model.showCloseHint(self.state.text(
                    "\(window.appName) 的窗口列表读取失败，无法确认「\(window.title)」是否已关闭。卡片会保留，稍后刷新。",
                    "\(window.appName)'s window list could not be read, so whether “\(window.title)” closed is unknown. The card stays and the next refresh settles it."))
                // Keeping the card is only half the contract: when the list becomes
                // readable again the panel has to follow, without waiting for a reopen.
                self.reconcileUnconfirmedClose(window, model: model, session: model.session, attempt: 1)
            }
        }
    }
    /// Puts a card back after a close that did not stick, and drops only that card's dust.
    private func restoreClosePresentation(_ model: SwitcherModel, id: String, rect: CGRect?) {
        if let rect { CloseDissolveOverlay.shared.cancel(in: rect) }
        model.cancelDeparture(id)
    }
    /// The app is asking something before it will close. The switcher panel would cover
    /// that question, which is what the old footer hint did: it named a save dialog the
    /// user could not see.
    private func revealCloseConfirmation(_ window: HubWindow, fromSwitcher: Bool) {
        if fromSwitcher { dismissSwitcher(restoreFocus: false) }
        windows.focus(element: window.element, pid: window.pid)
    }
    /// Re-reads the inventory a few times after an unconfirmed close so the card converges
    /// once the window list can be read again. Bounded: a window that never becomes
    /// readable keeps its card, which is the safer failure.
    private func reconcileUnconfirmedClose(_ window: HubWindow, model: SwitcherModel,
                                           session: UInt64, attempt: Int) {
        guard attempt <= 3 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1)) { [weak self, weak model] in
            guard let self, let model, self.switcherModel === model, model.isCurrent(session) else { return }
            Task { @MainActor in
                await self.windows.refresh()
                guard model.isCurrent(session) else { return }
                model.update(self.windows.filtered())
                model.loading = false
                let stillListed = model.items.contains(where: { $0.id == window.id })
                PerfLog.mark("switcher.close.reconcile",
                             "attempt=\(attempt) id=\(window.id) stillListed=\(stillListed ? 1 : 0) items=\(model.items.count) windows=\(self.state.windows.count)")
                if stillListed {
                    self.reconcileUnconfirmedClose(window, model: model, session: session, attempt: attempt + 1)
                }
            }
        }
    }
    /// Close from a menu instead of the switcher.
    ///
    /// The bar and the launcher have no inline surface, and their close actions are
    /// explicit menu picks, so the app-wide alert is the right channel there. The switcher
    /// keeps its own hint next to the card. One router per entry point is the point.
    func closeFromMenu(_ window: HubWindow) {
        windows.close(window) { [weak self] outcome in
            guard let self, let message = self.menuCloseMessage(outcome, window: window) else { return }
            self.state.notice = message
        }
    }
    private func menuCloseMessage(_ outcome: WindowService.CloseOutcome, window: HubWindow) -> String? {
        switch outcome {
        case .closed:
            return nil
        case .stillOpen(let block):
            switch block {
            case .confirmation:
                revealCloseConfirmation(window, fromSwitcher: false)
                return state.text("\(window.appName) 正在询问是否关闭「\(window.title)」。",
                                  "\(window.appName) is asking before it closes “\(window.title)”.")
            case .refused:
                return state.text("没能关闭 \(window.appName) 的「\(window.title)」。",
                                  "Could not close “\(window.title)” in \(window.appName).")
            }
        case .unconfirmed:
            return state.text("\(window.appName) 的窗口列表读取失败，无法确认「\(window.title)」是否已关闭。",
                              "\(window.appName)'s window list could not be read, so whether “\(window.title)” closed is unknown.")
        case .failed(let error):
            return Self.closeFailureHint(error, app: window.appName, title: window.title, english: state.english)
        }
    }
    /// The one place a failed close is named.
    ///
    /// A window that cannot be read and an application that refuses to close are different
    /// problems, and the card hint is the only place either is shown: a failed window action
    /// started in the switcher used to raise a modal alert over the settings page instead.
    /// Both name the application and the window, because the title alone is ambiguous when
    /// several apps show the same document.
    nonisolated static func closeFailureHint(_ error: AXError, app: String, title: String,
                                             english: Bool) -> String {
        func t(_ zh: String, _ en: String) -> String { english ? en : zh }
        switch error {
        case .actionUnsupported, .attributeUnsupported:
            return t("\(app) 不支持关闭「\(title)」。", "\(app) does not support closing “\(title)”.")
        case .cannotComplete:
            return t("\(app) 没有响应，未能关闭「\(title)」。", "\(app) is not responding, so “\(title)” was not closed.")
        case .invalidUIElement:
            return t("「\(title)」已经关闭或不存在了。", "“\(title)” has already closed or no longer exists.")
        case .apiDisabled:
            return t("辅助功能权限不可用，无法关闭「\(title)」。请在系统设置中重新授权。",
                     "Accessibility access is unavailable, so “\(title)” could not be closed. Re-authorise it in System Settings.")
        default:
            return t("无法关闭 \(app) 的「\(title)」（AX 错误 \(error.rawValue)）。",
                     "Could not close “\(title)” in \(app) (AX error \(error.rawValue)).")
        }
    }
    /// Renders one card region from the panel's own view hierarchy.
    ///
    /// `cacheDisplay` produces the card exactly as drawn and in the correct orientation.
    /// `CALayer.render` looked cheaper but hands back a bottom-up image for this flipped
    /// hosting view, which showed the tiles upside down; the measured saving was not worth
    /// a wrong picture.
    /// Inset from the card's rounded corners so the field sits inside the shape instead of
    /// a hard rectangle with the title or the close button cut out of it.
    private func dissolveRect(_ card: CGRect) -> CGRect {
        let inset: CGFloat = 8
        return CGRect(x: card.minX + inset, y: card.minY + inset,
                      width: max(0, card.width - inset * 2),
                      height: max(0, card.height - inset * 2))
    }

    private func cardImage(_ cocoaRect: CGRect) -> CGImage? {
        guard let panel = switcher, let view = panel.contentView else { return nil }
        guard cocoaRect.height > 8 else { return nil }
        let windowRect = panel.convertFromScreen(cocoaRect)
        let viewRect = view.convert(windowRect, from: nil)
        guard viewRect.width > 4, viewRect.height > 4,
              view.bounds.intersects(viewRect) else { return nil }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: viewRect) else { return nil }
        view.cacheDisplay(in: viewRect, to: rep)
        return rep.cgImage
    }

    func dismissSwitcher(restoreFocus: Bool = false) {
        restoreHotkeysWhenClear()
        switcherGeneration &+= 1
        switcherRefreshTask?.cancel(); switcherRefreshTask = nil
        switcherModel?.endInput?()
        switcherModel?.isPresented = false
        switcherModel?.loading = false
        CloseDissolveOverlay.shared.cancelAll()
        // Stay ordered at alpha 0. orderOut threw away later thumbnail paints, so the
        // next shortcut showed the old cards and then animated the new ones in.
        if let panel = switcher {
            if panel.isKeyWindow { panel.resignKey() }
            parkSwitcher(panel)
        }
        // Cancelling returns the user to where they were. Activating a window does not
        // ask for this: the target app is about to take focus itself.
        let returnToSettings = restoreFocus
            && (switcherOriginApp == nil || switcherOriginApp == Bundle.main.bundleIdentifier)
        if returnToSettings {
            (mainWindow as? HubSettingsWindow)?.restoreIfPanelStartedHere()
        } else {
            (mainWindow as? HubSettingsWindow)?.restoreAfterPanel = false
        }
        if restoreFocus, let origin = switcherOriginApp, origin != Bundle.main.bundleIdentifier,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: origin).first,
           !app.isTerminated, !app.isActive {
            app.activate()
        }
    }
    /// Brings the global hotkeys back once the gesture that opened the switcher is over.
    ///
    /// Re-registering inside `dismissSwitcher` raced the auto-repeat: the modifier was still
    /// held after the commit, so the next repeat was caught by the freshly registered
    /// hotkey and the panel the person had just dismissed came straight back. Waiting for
    /// every modifier to be released costs nothing and closes that window.
    private func restoreHotkeysWhenClear(_ attempt: Int = 0) {
        guard hotkeysSuspended else { return }
        let held: NSEvent.ModifierFlags = [.option, .command, .control, .shift]
        if NSEvent.modifierFlags.intersection(held).isEmpty || attempt >= 100 {
            hotkeysSuspended = false
            state.shortcutConflicts = hotkeys.configure(state.preferences)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in
            self?.restoreHotkeysWhenClear(attempt + 1)
        }
    }
    /// Files dropped on a stack in the app bar. Option-drag copies, matching the
    /// Finder and the system Dock; a plain drag moves.
    func move(_ urls: [URL], into stack: DockStack) {
        guard !urls.isEmpty else { return }
        let copy = NSEvent.modifierFlags.contains(.option)
        Task {
            let outcome = await Task.detached(priority: .userInitiated) { FileTransfer.perform(urls, into: stack.url, copy: copy) }.value
            let verb = copy ? state.text("已复制", "Copied") : state.text("已移动", "Moved")
            if outcome.failures.isEmpty {
                TransientToast.show(state.text("\(verb) \(outcome.completed) 项到「\(stack.name)」", "\(verb) \(outcome.completed) items into \(stack.name)"))
            } else {
                state.notice = state.text("已处理 \(outcome.completed) 项。", "Processed \(outcome.completed) items.") + "\n" + outcome.failures.joined(separator: "\n")
            }
        }
    }
    /// Files dropped on the Trash icon. Uses the system Trash, never a delete.
    func moveToTrash(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var moved = 0, failures: [String] = []
        for url in urls {
            do { try FileManager.default.trashItem(at: url, resultingItemURL: nil); moved += 1 }
            catch { failures.append(url.lastPathComponent + ": " + error.localizedDescription) }
        }
        if failures.isEmpty { TransientToast.show(state.text("已把 \(moved) 项移到废纸篓", "Moved \(moved) items to the Trash")) }
        else { state.notice = failures.joined(separator: "\n") }
    }
    /// Permanently erase what is in the user's own Trash. This is the one irreversible
    /// action in the app bar, so the view asks for confirmation first, and this only ever
    /// walks `TrashFolders.userTrash()` — never a path derived from anything else.
    func emptyTrash() {
        let trash = TrashFolders.userTrash()
        let entries = TrashFolders.contentsOfUserTrash()
        guard !entries.isEmpty else { return }
        var removed = 0, failures: [String] = []
        for url in entries {
            // Belt and braces: every candidate must sit inside the Trash we resolved.
            guard url.standardizedFileURL.path.hasPrefix(trash.path + "/") else { continue }
            do { try FileManager.default.removeItem(at: url); removed += 1 }
            catch { failures.append(url.lastPathComponent + ": " + error.localizedDescription) }
        }
        if failures.isEmpty {
            TransientToast.show(state.text("已清倒废纸篓（\(removed) 项）", "Emptied the Trash (\(removed) items)"))
        } else {
            state.notice = state.text("\(removed) 项已删除，部分未能删除：", "\(removed) removed, some could not be deleted:")
                + "\n" + failures.joined(separator: "\n")
        }
    }
    /// Opens files with a specific app, used when a document is dropped on an
    /// icon in the app bar.
    func open(_ urls: [URL], with app: InstalledApp) {
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.open(urls, withApplicationAt: app.url, configuration: .init()) { [weak self] _, error in
            guard let error, let self else { return }
            Task { @MainActor in self.state.report(error) }
        }
    }
    func openApp(_ app: InstalledApp) {
        launcher?.orderOut(nil)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first
        let ticket: UUID?
        if running == nil || running?.isFinishedLaunching == false {
            // `begin` refuses while a launch is already pending, which is what keeps a burst
            // of clicks from issuing several requests. Counted so the acceptance run can
            // prove it rather than infer it from the visible status.
            guard let value = launches.begin(app.id) else { openApplicationSkipped += 1; return }
            ticket = value
            if let running { launches.opened(app.id, ticket: value, app: running, error: nil) }
        } else { ticket = nil }
        openApplicationCalls += 1
        NSWorkspace.shared.openApplication(at: app.url, configuration: .init()) { [weak self] application, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let ticket {
                    self.launches.opened(app.id, ticket: ticket, app: application, error: error)
                } else if let error { self.state.report(error) }
            }
        }
    }
    /// Requests that actually reached LaunchServices, and clicks that were folded into one.
    private(set) var openApplicationCalls = 0
    private(set) var openApplicationSkipped = 0
    func handleURL(_ url: URL) {
        guard !isFirstRunOnboardingActive else { presentOnboardingWindow(); return }
        let authenticatedCommand = FinderFileRequest.decode(url, token: files.commandToken) != nil
        Logger(subsystem: "dev.local.DesktopHub", category: "Finder").info("URL delivered to host; authenticated file command: \(authenticatedCommand)")
        if url.isFileURL { showMain(module: .files); archives.select(url) }
        else if let request = FinderFileRequest.decode(url, token: files.commandToken), state.enabled(.files) {
            if request.action == .extractHere || request.action == .extractTo {
                showMain(module: .files)
                if let source = request.selection.first { archives.fromContextMenu(source, chooseDestination: request.action == .extractTo) }
            } else if request.action == .review {
                files.perform(request); showMain(module: .files); objectWillChange.send()
            } else {
                // The authenticated Finder action is the user's chosen operation.
                HubSettingsWindow.activateForOverlay(); files.perform(request)
            }
        }
        else if let request = FinderArchiveRequest.decode(url, token: files.commandToken), state.enabled(.files) {
            showMain(module: .files)
            archives.fromContextMenu(request.source, chooseDestination: request.action == .chooseDestination)
        } else if files.receive(url) { showMain(module: .files); objectWillChange.send() }
    }
    private func performShortcut(_ action: ShortcutAction, viaHotkey: Bool = false) {
        guard !isFirstRunOnboardingActive else { presentOnboardingWindow(); return }
        let release: ShortcutModifiers = viaHotkey ? state.shortcut(action).modifiers : []
        switch action {
        case .launcher: showLauncher()
        case .switcher: showSwitcher(release: release)
        case .switcherApp: showSwitcher(app: switcherModel?.isPresented == true ? switcherOriginApp : NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                                        release: release)
        case .switcherSearch: showSwitcher(focusSearch: true, release: release)
        case .captureArea: capture.capture(.area)
        case .captureWindow: capture.capture(.window)
        case .captureScreen: capture.capture(.screen)
        case .pickColor: capture.pickColor()
        case .recordToggle: if state.recording { recorder.stop() } else { recorder.start() }
        case .tileLeft: windows.placeOnFront(.left)
        case .tileRight: windows.placeOnFront(.right)
        case .tileMaximize: windows.placeOnFront(.maximize)
        case .tileCenter: windows.placeOnFront(.center)
        case .tileRestore: windows.placeOnFront(.restore)
        case .toggleShelf: shelfPanel.toggle()
        case .openSettings: showMain()
        case .focusMode: focusMode.toggle()
        }
    }
    private func rebuildMenu() {
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, represented: Any? = nil) {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self; entry.representedObject = represented; menu.addItem(entry)
        }
        if isFirstRunOnboardingActive {
            item(state.text("继续配置 Wisp…", "Continue Wisp Setup…"), #selector(menuSettings))
            menu.addItem(.separator())
            item(state.text("退出", "Quit"), #selector(menuQuit))
            statusItem?.menu = menu
            statusItem?.button?.contentTintColor = nil
            return
        }
        item(state.text("打开 Wisp…", "Open Wisp…"), #selector(menuSettings))
        menu.addItem(.separator())
        if state.enabled(.switcher) {
            let focus = NSMenuItem(title: focusMode.isEngaged
                ? state.text("退出专注模式", "Leave focus mode")
                : state.text("进入专注模式", "Enter focus mode"),
                action: #selector(menuFocusMode), keyEquivalent: "")
            focus.target = self
            menu.addItem(focus)
            let workbenchItem = NSMenuItem(title: state.text("工作台", "Workbenches"), action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            if workbenches.workbenches.isEmpty {
                let empty = NSMenuItem(title: state.text("还没有工作台", "No workbenches yet"), action: nil, keyEquivalent: "")
                empty.isEnabled = false; submenu.addItem(empty)
            }
            for workbench in workbenches.workbenches {
                let entry = NSMenuItem(title: workbench.name, action: #selector(menuWorkbench(_:)), keyEquivalent: "")
                entry.target = self; entry.representedObject = workbench.id.uuidString
                entry.state = workbenches.activeWorkbench == workbench.id ? .on : .off
                submenu.addItem(entry)
            }
            workbenchItem.submenu = submenu
            menu.addItem(workbenchItem)
            menu.addItem(.separator())
        }
        // Rescue entries live outside the module guard on purpose, but we only touch lazy
        // services when they were actually instantiated (or their real recovery files exist).
        if activatedServices.contains(.workbenches) || hasWorkbenchRecoveryRecordFile() {
            if workbenches.state == .failed {
                item(state.text("重试恢复窗口位置（\(workbenches.unresolvedTitles.count)）",
                                "Retry restoring window positions (\(workbenches.unresolvedTitles.count))"),
                     #selector(menuRetryWorkbench))
            }
            if workbenches.recordUnreadable {
                item(state.text("工作台恢复记录无法读取（已保留）", "Workbench recovery record unreadable (kept)"),
                     #selector(menuRevealRecoveryFolder))
            }
        }
        if activatedServices.contains(.focusMode) || hasFocusRecoveryRecordFile() {
            if focusMode.state == .failed {
                item(state.text("重试恢复隐藏的应用（\(focusMode.unresolvedCount)）",
                                "Retry showing hidden applications (\(focusMode.unresolvedCount))"),
                     #selector(menuRetryFocus))
            }
        }
        // Titles follow the live bindings, so a rebound key never leaves the
        // status menu advertising the old one.
        for action in ShortcutAction.allCases {
            if let module = action.module, !state.enabled(module) { continue }
            let combo = state.shortcut(action)
            guard combo.isBound else { continue }
            var title = action.title(english: state.english)
            if action == .recordToggle, state.recording { title = state.text("停止录制并保存", "Stop & save recording") }
            item(title + "    " + combo.display, #selector(menuAction(_:)), represented: action.rawValue)
        }
        menu.addItem(.separator()); item(state.text("快捷键…", "Shortcuts…"), #selector(menuShortcuts))
        item(state.text("检查更新…", "Check for Updates…"), #selector(menuCheckForUpdates))
        item(state.text("重新运行配置引导…", "Run Setup Assistant…"), #selector(menuRunOnboarding))
        item(state.text("退出", "Quit"), #selector(menuQuit))
        statusItem?.menu = menu
        let focusEngaged = activatedServices.contains(.focusMode) ? focusMode.isEngaged : false
        statusItem?.button?.contentTintColor = focusEngaged ? .controlAccentColor : (state.recording ? .systemRed : nil)
    }
    @objc private func menuSettings() { DispatchQueue.main.async { [weak self] in self?.showMain() } }
    @objc private func menuShortcuts() { DispatchQueue.main.async { [weak self] in self?.showShortcuts() } }
    @objc private func menuCheckForUpdates() { DispatchQueue.main.async { [weak self] in self?.checkForUpdatesFromMenu() } }
    @objc private func menuRunOnboarding() { DispatchQueue.main.async { [weak self] in self?.startRerunOnboarding() } }
    @objc private func menuFocusMode() { DispatchQueue.main.async { [weak self] in self?.focusMode.toggle() } }
    @objc private func menuRetryWorkbench() { DispatchQueue.main.async { [weak self] in self?.workbenches.retryRestore() } }
    @objc private func menuRetryFocus() { DispatchQueue.main.async { [weak self] in self?.focusMode.leave(reason: "retry") } }
    @objc private func menuRevealRecoveryFolder() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSWorkspace.shared.activateFileViewerSelecting([self.state.directory])
        }
    }
    @objc private func menuWorkbench(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = UUID(uuidString: raw) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.workbenches.activeWorkbench == id { self.workbenches.leave() } else { self.workbenches.enter(id) }
        }
    }
    @objc private func menuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let action = ShortcutAction(rawValue: raw) else { return }
        // Finish NSMenu's tracking transaction before creating or activating a window.
        DispatchQueue.main.async { [weak self] in self?.performShortcut(action) }
    }
    @objc private func menuQuit() { quit() }

    private var quitTask: Task<Void, Never>?
    private(set) var quitPrepared = false
    private var quitPreparationInFlight = false
    private(set) var workbenchQuitPrepCount = 0
    /// Seam defaulting to `NSApp.terminate(nil)` so automated tests can exercise the
    /// exact menu quit -> workbench preparation -> `applicationShouldTerminate` flow
    /// without terminating the `xctest` host process.
    var requestTermination: () -> Void = { NSApp.terminate(nil) }

    /// Resets quit preparation after `applicationShouldTerminate` returns `.terminateCancel`
    /// so a subsequent Quit from the app or status menu re-enters the full quit flow cleanly.
    func cancelPreparedQuit() {
        quitTask?.cancel()
        quitTask = nil
        quitPreparationInFlight = false
        quitPrepared = false
        _updater?.handleTerminationCancelledDuringInstall()
    }

    /// Normal quit. The workbench restore is the same asynchronous transaction as leaving;
    /// the panel stays responsive while it runs, and termination starts only after it has
    /// settled or the bounded wait has expired. `applicationShouldTerminate` must not use
    /// `.terminateLater` here: `NSApplication.terminate` runs a nested event loop that does
    /// not execute the main-actor continuation, which hung the previous attempt.
    func quit() {
        guard !quitPreparationInFlight, quitTask == nil, !quitPrepared else { return }
        // Recording and in-flight onboarding commits own the termination alert first:
        // do not leave/disturb workbenches before the user answers the confirmation prompt.
        if state.recording || state.recordingBusy || onboardingSession?.committing == true || state.isCommittingOnboarding {
            requestTermination()
            return
        }
        if (!postLaunchServicesStarted && configureCallCount == 0) || !activatedServices.contains(.workbenches) {
            quitPrepared = true
            requestTermination()
            if !stopped {
                // Termination was cancelled (AppKit returned from `terminate(nil)` without quitting).
                quitPrepared = false
            }
            return
        }
        // The record is written before the first move; a quit this early only needs the
        // next launch to re-check it. Cancel the entering operation and keep the record,
        // rather than leaving a task that could still move windows during termination.
        guard workbenches.state != .entering else {
            workbenchQuitPrepCount += 1
            workbenches.restoreOnQuit()
            quitPrepared = true
            requestTermination()
            if !stopped {
                quitPrepared = false
            }
            return
        }
        quitPreparationInFlight = true
        quitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.workbenchQuitPrepCount += 1
            switch self.workbenches.state {
            case .active, .failed: self.workbenches.leave()
            case .idle, .restoring, .entering: break
            }
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                guard !Task.isCancelled else {
                    self.quitTask = nil
                    self.quitPreparationInFlight = false
                    return
                }
                let state = self.workbenches.state
                if state == .idle || state == .failed { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled else {
                self.quitTask = nil
                self.quitPreparationInFlight = false
                return
            }
            // The wait expired while the transaction was still in flight. Keep the record
            // and stop the queued work before terminating; the next launch proves it.
            let finalState = self.workbenches.state
            if finalState == .restoring || finalState == .entering {
                self.workbenches.restoreOnQuit()
            }
            self.quitTask = nil
            self.quitPreparationInFlight = false
            self.quitPrepared = true
            self.requestTermination()
            if !self.stopped {
                self.quitPrepared = false
            }
        }
    }

    func stop() {
        let quitStarted = CFAbsoluteTimeGetCurrent()
        PerfLog.markSync("app.quit.begin", "")
        stopped = true
        _updater?.stop()
        updateWindow.close()
        subscriptions.removeAll()
        state.preferencesChanged = nil
        windowBootstrapTask?.cancel()
        windowBootstrapTask = nil
        onboardingSession?.teardown()
        onboardingSession = nil
        if !postLaunchServicesStarted && configureCallCount == 0 {
            permissions.stop()
            hotkeysSuspended = false
            hotkeys.stop()
            PerfLog.markSync("app.quit.stop", String(format: "ms=%.2f onboarding=1", (CFAbsoluteTimeGetCurrent() - quitStarted) * 1000))
            return
        }
        // Only stop services that were actually activated so shutting down zero-module or
        // lightweight sessions never lazily spins up unused services.
        if activatedServices.contains(.focusMode) {
            focusMode.prepareForQuit()
        }
        if activatedServices.contains(.workbenches) {
            if !quitPrepared {
                let restoreStarted = CFAbsoluteTimeGetCurrent()
                workbenches.restoreOnQuit()
                PerfLog.markSync("app.quit.restore", String(format: "ms=%.2f", (CFAbsoluteTimeGetCurrent() - restoreStarted) * 1000))
            } else {
                PerfLog.markSync("app.quit.restore", "ms=0.00 prepared=1 wb=\(workbenches.state)")
            }
        }
        if activatedServices.contains(.windows) {
            windows.cancelFrameOperations()
            windows.stop()
        }
        launches.stop()
        launcherCorner.stop()
        launcherPinch.stop()
        if activatedServices.contains(.systemDock) {
            let service = systemDock
            systemDockQueue.sync {
                do { try service.setHidden(false) }
                catch { Logger(subsystem: "dev.local.DesktopHub", category: "SystemDock").error("Restore failed: \(error.localizedDescription, privacy: .public)") }
            }
        }
        if activatedServices.contains(.dock) {
            systemDockImporter.stop()
            dock.stop()
        }
        permissions.stop()
        if activatedServices.contains(.mouse) { mouse.stop() }
        if activatedServices.contains(.snap) { snap.stop() }
        if activatedServices.contains(.titlebarZoom) { titlebarZoom.stop() }
        if activatedServices.contains(.catalog) { catalog.stop() }
        hotkeysSuspended = false
        hotkeys.stop()
        if let existingArchives = _archives { existingArchives.cancel() }
        if activatedServices.contains(.files) { files.stop() }
        dismissSwitcher(); switcher?.close(); switcher = nil; switcherModel = nil
        if activatedServices.contains(.recordingUI) { recordingHUD.hide(); recordingRange.hide() }
        if activatedServices.contains(.shelf) { shelfPanel.hide() }
        activatedServices.removeAll()
        monitoredPermissionKinds.removeAll()
        PerfLog.markSync("app.quit.stop", String(format: "ms=%.2f", (CFAbsoluteTimeGetCurrent() - quitStarted) * 1000))
    }
}

final class KeyPanel: NSPanel {
    deinit { PerfLog.mark("panel.deinit", "") }
    private(set) var launcherHiddenAt: Date?
    override var canBecomeKey: Bool { true }
    var participatesAsMainWindow = true
    override var canBecomeMain: Bool { participatesAsMainWindow }
    private(set) var launcherInputOwner: UUID?
    private var launcherInput: ((NSEvent) -> Void)?
    private var launcherInputCancel: (() -> Void)?
    private var launcherBackgroundDrag: ((CGSize, Bool) -> Void)?
    func claimLauncherInput(owner: UUID, cancel: (() -> Void)? = nil, backgroundDrag: ((CGSize, Bool) -> Void)? = nil, handler: @escaping (NSEvent) -> Void) {
        launcherInputOwner = owner; launcherInput = handler; launcherBackgroundDrag = backgroundDrag; launcherInputCancel = cancel
    }
    func dragLauncherBackground(translation: CGSize, ended: Bool) {
        launcherBackgroundDrag?(translation, ended)
    }
    func releaseLauncherInput(owner: UUID) {
        // The outgoing home/folder view may dismantle after its replacement has attached.
        guard launcherInputOwner == owner else { return }
        launcherInputOwner = nil; launcherInput = nil; launcherBackgroundDrag = nil; launcherInputCancel = nil
    }
    override func orderOut(_ sender: Any?) {
        launcherInputCancel?()
        launcherHiddenAt = Date()
        NotificationCenter.default.post(name: .init("dev.local.DesktopHub.launcher.hide"), object: self)
        super.orderOut(sender)
    }
    override func sendEvent(_ event: NSEvent) {
        // Receive gestures before SwiftUI's text fields, buttons or hosting views consume them.
        if (event.type == .scrollWheel || event.type == .swipe), let launcherInput {
            launcherInput(event); return
        }
        super.sendEvent(event)
    }
}

/// One global hot key per user binding. The Carbon identifier is the action's
/// position in `ShortcutAction.allCases`, which is stable for a given build and
/// carries no state of its own.
@MainActor
final class HotkeyService {
    var action: ((ShortcutAction) -> Void)?
    private static let actions = ShortcutAction.allCases
    private static let signature: OSType = 0x44487562
    private var references: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            MainActor.assumeIsolated {
                Unmanaged<HotkeyService>.fromOpaque(userData).takeUnretainedValue().dispatch(id: key.id)
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
    private func dispatch(id: UInt32) {
        let index = Int(id) - 1
        guard index >= 0, index < Self.actions.count else { return }
        action?(Self.actions[index])
    }
    /// Registers every binding that is switched on. Combinations the system
    /// will not accept are skipped and returned so the settings pane can say
    /// why: either the combination is unusable, macOS keeps it, or another app
    /// already owns it.
    func configure(_ p: HubPreferences) -> [ShortcutConflict] {
        stop()
        var refused: [ShortcutConflict] = []
        for (action, combo) in ShortcutInspector.active(p) {
            guard combo.isUsable, !combo.isReservedBySystem else { continue }
            guard let index = Self.actions.firstIndex(of: action) else { continue }
            var reference: EventHotKeyRef?
            let identifier = EventHotKeyID(signature: Self.signature, id: UInt32(index + 1))
            if RegisterEventHotKey(combo.keyCode, combo.modifiers.rawValue, identifier, GetApplicationEventTarget(), 0, &reference) == noErr, let reference {
                references.append(reference)
            } else {
                refused.append(ShortcutConflict(kind: .taken, action: action, other: nil, combo: combo))
            }
        }
        return refused
    }
    func stop() { references.forEach { UnregisterEventHotKey($0) }; references.removeAll() }
}

@MainActor
final class DockController: DockDropRouting {
    weak var coordinator: HubCoordinator?
    let model = DockModel()
    let lens = DockLensController()
    /// Watches the stack folders and the Trash so the badges and the bin's state update the
    /// moment something changes, instead of polling. This is PrimoDock's `FolderWatch`.
    private let folderWatch = DockFolderWatch()
    private let applicationBadges = DockApplicationBadges()
    private var panels: [UInt32: NSPanel] = [:]
    private var panelFrames: [UInt32: NSRect] = [:]
    /// The glass rect of each bar in screen coordinates, so the pointer can be mapped into
    /// the bar's own space even though the window is taller than the bar.
    private var bars: [UInt32: NSRect] = [:]
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var lensMonitor: Any?
    private var lensLocalMonitor: Any?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var distributedObservers: [(DistributedNotificationCenter, NSObjectProtocol)] = []
    private var subscriptions: Set<AnyCancellable> = []
    private var refreshTask: Task<Void, Never>?
    private var visibilityTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var visibility: [UInt32: DockVisibility] = [:]
    private var menuTrackingDepth = 0
    private var cursorResetScheduled = false
    private var benchmarkStarted = false
    private var previewBenchStarted = false
    private var sizeBenchStarted = false
    private var cursorProbeStarted = false
    private var glassTintKey: String?
    private var watchedPaths: [String] = []
    /// Work area the bar was last laid out against, per display.
    /// This is the corrected frame, not AppKit's possibly stale `visibleFrame`.
    private var laidOutVisible: [UInt32: CGRect] = [:]
    /// `left` / `right` / `bottom` while the system Dock is hidden; nil while it is showing.
    private var hiddenSystemDockEdge: String?
    private var screenFollow: Task<Void, Never>?
    private(set) var panelCreationCount = 0
    private var started = false
    init(coordinator: HubCoordinator) { self.coordinator = coordinator }
    func start() {
        guard let c = coordinator else { return }
        // `configure` runs on every preference change, including each tick of a size
        // slider. Re-registering watchers and rebuilding every panel there is what made
        // resizing the bar stutter, so only the first call does the setup.
        guard !started else { return }
        started = true
        // Off unless the diagnostic was requested; then it samples at 20 Hz and logs only
        // when the cursor changes while the pointer is on the bar.
        cursorWatch.start()
        folderWatch.onChange = { [weak self] in
            guard let self, let c = self.coordinator else { return }
            self.model.refreshBadges(c.state, force: true)
        }
        if observers.isEmpty {
            for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
                let center = NSWorkspace.shared.notificationCenter
                let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in
                    // The running-app snapshot is only as fresh as the last workspace event.
                    self?.model.invalidateRunningApps()
                    if name == NSWorkspace.activeSpaceDidChangeNotification || name == NSWorkspace.willSleepNotification || name == NSWorkspace.didWakeNotification {
                        self?.model.dismissPopovers(); self?.coordinator?.windows.clearPreviews()
                        self?.panelFrames.removeAll()
                    }
                    self?.scheduleRefresh()
                } }
                observers.append((center, token))
            }
            let center = NotificationCenter.default
            let token = center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in
                self?.panelFrames.removeAll(); self?.glassTintKey = nil; self?.refresh()
            } }
            observers.append((center, token))
            let glassToken = center.addObserver(forName: LiquidGlassAppearance.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.glassTintKey = nil; self?.refresh() }
            }
            observers.append((center, glassToken))
            // Appearance and "reduce transparency" changes the material itself; a wallpaper
            // change changes what the plate samples. Both invalidate the tint sample.
            for name in [NSWorkspace.accessibilityDisplayOptionsDidChangeNotification] {
                let token = NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.glassTintKey = nil; self?.refresh() }
                }
                observers.append((NSWorkspace.shared.notificationCenter, token))
            }
            let desktop = DistributedNotificationCenter.default()
            let desktopToken = desktop.addObserver(forName: .init("com.apple.desktop"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.glassTintKey = nil; self?.scheduleRefresh() }
            }
            distributedObservers.append((desktop, desktopToken))
            // Hiding or showing the system Dock changes visibleFrame and does not post
            // a screen-parameter notification. A later screenshot sometimes does, which
            // is why the bar used to drop only then.
            let dockPrefs = desktop.addObserver(forName: .init("com.apple.dock.prefchanged"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.noteSystemDockChanged() }
            }
            distributedObservers.append((desktop, dockPrefs))
            for name in [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
                let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.menuTrackingDepth = max(0, self.menuTrackingDepth + (name == NSMenu.didBeginTrackingNotification ? 1 : -1))
                        self.scheduleVisibilityUpdate()
                    }
                }
                observers.append((center, token))
            }
            c.state.$apps.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
            c.state.$windows.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
            model.$stacks.dropFirst().sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
            model.$previewAppID.combineLatest(model.$stackID, model.$draggingID).dropFirst().sink { [weak self] _ in self?.scheduleVisibilityUpdate() }.store(in: &subscriptions)
            model.$stackID.sink { [weak self] id in self?.updateFolderTyping(id != nil) }.store(in: &subscriptions)
        }
        refresh()
        applicationBadges.start(model: model)
    }
    var allowsDockDrop: Bool { coordinator?.state.enabled(.dock) == true && !model.locked }
    /// Kept so the acceptance harness can force a repaint after moving a window.
    func invalidateGlassTint() { glassTintKey = nil; refresh() }
    /// Bar rectangles in screen coordinates, for the acceptance runner.
    var acceptanceBars: [UInt32: NSRect] { bars }
    /// Opt-in cursor diagnostic; no work unless `DESKTOPHUB_CURSOR_WATCH` is set.
    lazy var cursorWatch = CursorWatch(controller: self)
    /// Counters for the acceptance report.
    var cursorWatchSummary: String { cursorWatch.summary }
    /// The bar windows themselves, so the runner can tell a popover from the bar.
    var acceptancePanelWindows: Set<Int> { Set(panels.values.map(\.windowNumber)) }
    /// Drag sessions actually begun, so a test can tell "cancelled on purpose" from
    /// "the gesture never started". The request, willBegin and end callbacks are counted
    /// separately: a request alone does not prove AppKit delivered the session.
    private(set) var dragSessionStarts = 0
    private(set) var dragSessionWillBegins = 0
    private(set) var dragSessionEnds = 0
    func noteDragSessionStart() { dragSessionStarts += 1 }
    func noteDragSessionWillBegin() { dragSessionWillBegins += 1 }
    func noteDragSessionEnd() { dragSessionEnds += 1 }
    /// How each icon click was routed. A burst of clicks on a starting app must not turn
    /// into a burst of launches, so the decision each click took is part of the record.
    private(set) var clickDecisions: [String: Int] = [:]
    func noteClickDecision(_ decision: DockClickDecision) {
        clickDecisions["\(decision)", default: 0] += 1
    }
    /// Which view the bar would hit at a screen point, and the panel's own frame.
    ///
    /// This is the missing piece when a synthetic pointer fails to register as hovering:
    /// it separates "the pointer never reached our window" from "the bar did not report the
    /// hover", which are different problems with different owners.
    func acceptanceHit(at point: NSPoint) -> (hit: String, panel: NSRect?) {
        acceptanceTarget(at: point).map { ($0.hit, $0.frame) } ?? ("outside", nil)
    }
    /// Full description of what sits under a screen point: window, level, frame, and the
    /// deepest view, plus the point in window and view coordinates.
    func acceptanceTarget(at point: NSPoint) -> (hit: String, frame: NSRect, window: Int, level: Int, local: NSPoint)? {
        for panel in panels.values where panel.frame.contains(point) {
            guard let content = panel.contentView else { return nil }
            let local = content.convert(point, from: nil)
            let hit = content.hitTest(local).map { String(describing: type(of: $0)) } ?? "nil"
            return (hit, panel.frame, panel.windowNumber, panel.level.rawValue, local)
        }
        return nil
    }
    /// Inputs of the visual transform, for the acceptance runner.
    func acceptanceLensState(for appID: String) -> String {
        guard let index = model.slots.firstIndex(where: {
                  if case .app(let id) = $0.kind { return id == appID }
                  return false
              }), index < model.centers.count else { return "no-slot" }
        let center = model.centers[index]
        return String(format: "center=%.1f pointer=%.1f amount=%.2f strength=%.2f scale=%.3f icon=%.1f magnified=%.1f base=%@",
                      center, lens.lens.x.value, lens.lens.amount.value, lens.lens.amount.value,
                      lens.lens.scale(center: center, metrics: model.metrics),
                      model.metrics.iconSize, model.metrics.magnifiedIconSize,
                      acceptanceHandleFrame(for: appID).map { fmtRectForDebug($0) } ?? "nil")
    }
    private func fmtRectForDebug(_ rect: NSRect) -> String {
        String(format: "%.0fx%.0f", rect.width, rect.height)
    }
    /// Current lens scale for a point on the bar, for the acceptance runner.
    func lensScale(at point: CGPoint) -> Double {
        guard let bar = bars.values.first(where: { $0.contains(point) }) else { return 1 }
        let center = Double(point.x - bar.minX)
        return lens.lens.scale(center: center, metrics: model.metrics)
    }
    /// The real frame of an icon's drag handle, in screen coordinates.
    ///
    /// The handle is the view the drag system hit-tests, so its frame is the authoritative
    /// grab point — more reliable than inferring a position from the lens state.
    func acceptanceHandleFrame(for appID: String) -> NSRect? {
        for panel in panels.values {
            guard let content = panel.contentView,
                  let handle = Self.findHandle(in: content, appID: appID) else { continue }
            return panel.convertToScreen(handle.convert(handle.bounds, to: nil))
        }
        return nil
    }
    private static func findHandle(in view: NSView, appID: String) -> DockDragHandleView? {
        if let handle = view as? DockDragHandleView, handle.applicationID == appID { return handle }
        for sub in view.subviews {
            if let found = findHandle(in: sub, appID: appID) { return found }
        }
        return nil
    }
    /// Re-applies the current preferences to the bar without re-registering watchers.
    func applyPreferences() { refresh() }
    /// Follows the system Dock into its new reserved region.
    ///
    /// `visibleFrame` updates after Dock has restarted, not when the preference is
    /// written. Checking for a couple of seconds covers that gap without a timer
    /// that runs for the life of the bar.
    func noteSystemDockChanged() {
        guard coordinator?.state.enabled(.dock) == true else { return }
        coordinator?.systemDockImporter.scheduleMirror()
        hiddenSystemDockEdge = Self.hiddenDockEdge()
        refresh()
        screenFollow?.cancel()
        screenFollow = Task { @MainActor [weak self] in
            for _ in 0..<24 {
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled, self.coordinator?.state.enabled(.dock) == true else { return }
                let edge = Self.hiddenDockEdge()
                if edge != self.hiddenSystemDockEdge { self.hiddenSystemDockEdge = edge }
                guard self.workAreaMoved() else { continue }
                self.refresh()
            }
        }
    }
    /// Which display edge the system Dock still occupies, once it is actually hidden.
    /// A missing orientation is the bottom edge, matching the system Dock.
    private static func hiddenDockEdge() -> String? {
        let domain = "com.apple.dock" as CFString
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let hidden = (CFPreferencesCopyValue("autohide" as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? NSNumber)?.boolValue == true
        guard hidden else { return nil }
        switch CFPreferencesCopyValue("orientation" as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String {
        case "left": return "left"
        case "right": return "right"
        default: return "bottom"
        }
    }
    private func workFrame(of screen: NSScreen) -> CGRect {
        DockWorkArea.clearingHiddenDock(reported: screen.visibleFrame, display: screen.frame, edge: hiddenSystemDockEdge)
    }
    private func workAreaMoved() -> Bool {
        guard let c = coordinator else { return false }
        let screens = c.state.preferences.dockAllScreens ? NSScreen.screens : Array(NSScreen.screens.prefix(1))
        for screen in screens {
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { continue }
            let visible = workFrame(of: screen)
            if let previous = laidOutVisible[id] {
                if DockWorkArea.moved(previous, visible) { return true }
            } else {
                return true
            }
        }
        return false
    }
    /// Folder search needs a key window. Icon clicks do not, so the front app keeps the keyboard.
    private func updateFolderTyping(_ open: Bool) {
        for case let panel as DockBarPanel in panels.values {
            panel.allowsKey = open
            if !open, panel.isKeyWindow { panel.resignKey() }
        }
    }
    func acceptBarDrop(_ pasteboard: NSPasteboard, at point: CGPoint) -> Bool {
        guard allowsDockDrop else { return false }
        if let id = pasteboard.string(forType: DockDragHandleView.idType) { return commitDrop(id, at: point) }
        guard let c = coordinator, let (target, after) = dropLocation(at: point) else { return false }
        return DockDrop.accept(DockDragHandleView.providers(from: pasteboard), coordinator: c, before: target, openWith: nil, after: after)
    }
    private func dropLocation(at point: CGPoint) -> (String?, Bool)? {
        guard let bar = bars.values.first(where: { $0.contains(point) }) else { return nil }
        let candidates: [(id: String, center: Double)] = model.slots.enumerated().compactMap { index, slot in
            guard index < model.centers.count else { return nil }
            switch slot.kind {
            case .app, .stack, .spacer: return (slot.id, model.centers[index])
            default: return nil
            }
        }
        if candidates.isEmpty { return (nil, false) } // An empty bar may accept its first app.
        guard let target = DockInteractionGeometry.dropTarget(point: point, bar: bar, vertical: model.vertical, candidates: candidates) else { return nil }
        return (target.id, target.after)
    }

    func previewDrop(at point: CGPoint) {
        guard let (target, after) = dropLocation(at: point), let target else { return }
        model.previewDrag(target: target, after: after)
    }
    func commitDrop(_ payload: String, at point: CGPoint) -> Bool {
        guard let (target, after) = dropLocation(at: point) else {
            // A drop that resolves to nothing is why a drag can end with no change; the point
            // is recorded so it can be told apart from "the order was already correct".
            PerfLog.mark("dock.drop", "payload=\(payload) point=\(Int(point.x)),\(Int(point.y)) target=nil bars=\(bars.count)")
            return false
        }
        PerfLog.mark("dock.drop", "payload=\(payload) point=\(Int(point.x)),\(Int(point.y)) target=\(target ?? "end") after=\(after)")
        return moveItem(payload, before: target, after: after)
    }
    @discardableResult func moveItem(_ payload: String, before target: String?, after: Bool = false) -> Bool {
        guard let c = coordinator, allowsDockDrop else { return false }
        Logger(subsystem: "dev.local.DesktopHub", category: "DockDrag").info("commit source=\(payload, privacy: .public) target=\(target ?? "end", privacy: .public) after=\(after)")
        let visible: [DockItem] = model.slots.compactMap { slot in
            switch slot.kind {
            case .app(let id): return DockItem(app: id)
            case .stack(let path): return DockItem(stack: path)
            case .spacer(let kind): return DockItem(id: slot.id, kind: .spacer, value: kind.rawValue)
            default: return nil
            }
        }
        return c.state.reorderDockPayload(payload, before: target, after: after, visible: visible)
            || c.state.placeDockPayload(payload, before: target, after: after)
    }
    private func scheduleRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor [weak self] in
            // A burst of workspace notifications (activate + window list + space) is one
            // repaint. Yielding only coalesced within a single run-loop turn.
            do { try await Task.sleep(for: .milliseconds(24)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.refreshTask = nil; self?.refresh()
        }
    }
    private func refresh() {
        guard let c = coordinator, c.state.enabled(.dock) else { return }
        let perfStart = PerfLog.enabled ? CFAbsoluteTimeGetCurrent() : 0
        defer { if PerfLog.enabled { PerfLog.since(perfStart, "dock.refresh", "slots=\(model.slots.count) panels=\(panels.count)") } }
        let p = c.state.preferences
        let screens = p.dockAllScreens ? NSScreen.screens : Array(NSScreen.screens.prefix(1))
        // Fit against the tightest display the bar appears on, so it can never overflow one
        // of them and be clipped at the ends.
        let verticalEdge = p.dockEdge != "bottom"
        // Reserve the lens' outward push on both ends, so fitting leaves room for it.
        let preferred = p.dockMetrics
        let margin = preferred.magnifies ? DockMagnification.displacement(distance: .infinity, metrics: preferred) : 0
        let availableLength = (screens.map { verticalEdge ? self.workFrame(of: $0).height : self.workFrame(of: $0).width }.min() ?? 1200) - 2 * margin
        model.update(c.state, availableLength: availableLength)
        if PerfLog.enabled { PerfLog.since(perfStart, "dock.refresh.afterModel") }
        configureVisibilityMonitoring(enabled: p.dockAutoHide)
        let ids = Set(screens.compactMap { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value })
        for id in Array(panels.keys) where !ids.contains(id) {
            panels.removeValue(forKey: id)?.close(); visibility.removeValue(forKey: id)
            panelFrames.removeValue(forKey: id); bars.removeValue(forKey: id); laidOutVisible.removeValue(forKey: id)
        }
        for screen in screens {
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { continue }
            let visible = workFrame(of: screen)
            laidOutVisible[id] = visible
            let available = visible.size
            let size = model.windowSize(available: available)
            let bar = model.barSize(available: available)
            // The window carries transparent headroom above the bar for the magnified icon,
            // so the bar's own bottom edge is what the edge gap positions.
            let origin = NSPoint(x: model.vertical ? (p.dockEdge == "left" ? visible.minX + 8 : visible.maxX - size.width - 8) : visible.midX - size.width / 2,
                                 y: model.vertical ? visible.midY - size.height / 2 : visible.minY)
            // Compare against device-pixel-aligned geometry; fractional slider values must
            // not trigger another resize on every app/window notification after rounding.
            let scale = screen.backingScaleFactor
            let frame = NSRect(x: (origin.x * scale).rounded() / scale, y: (origin.y * scale).rounded() / scale,
                               width: ceil(size.width * scale) / scale, height: ceil(size.height * scale) / scale)
            // Where the glass sits inside the window, in the window's own coordinates.
            let lensInset = model.lensMargin
            let barRect: NSRect
            switch p.dockEdge {
            case "left": barRect = NSRect(x: 0, y: (size.height - bar.height) / 2, width: bar.width, height: bar.height)
            case "right": barRect = NSRect(x: size.width - bar.width, y: (size.height - bar.height) / 2, width: bar.width, height: bar.height)
            default: barRect = NSRect(x: lensInset, y: p.dockMetrics.bottomMargin, width: bar.width, height: bar.height)
            }
            let panel: NSPanel
            let content: DockPanelContent
            if let existing = panels[id], let view = existing.contentView as? DockPanelContent {
                panel = existing; content = view
            }
            else {
                panel = DockBarPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                // A key panel would otherwise vanish when the app deactivates. The bar has to stay.
                panel.hidesOnDeactivate = false
                // The system Dock owns a screen-sized tracking window at Dock
                // level. Keep our input surface above it, but below system menus.
                panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false; panel.isReleasedWhenClosed = false
                panel.animationBehavior = .none
                // The bar has to see the pointer while another app is frontmost, which is
                // what drives the lens and the hover preview.
                panel.acceptsMouseMovedEvents = true
                content = DockPanelContent(frame: NSRect(origin: .zero, size: size))
                content.autoresizingMask = [.width, .height]
                content.install(DockView(coordinator: c, model: model, lens: lens), frame: NSRect(origin: .zero, size: size))
                panel.contentView = content
                panels[id] = panel; panelCreationCount += 1
                let created = panelCreationCount
                Logger(subsystem: "dev.local.DesktopHub", category: "Performance").info("dock panel created total=\(created)")
            }
            if let bar = panel as? DockBarPanel { bar.allowsKey = model.stackID != nil }
            content.router = self
            content.apply(barRect: barRect)
            content.cornerRadius = CGFloat(model.metrics.cornerRadius)
            let barScreen = NSRect(x: frame.minX + barRect.minX, y: frame.minY + barRect.minY, width: barRect.width, height: barRect.height)
            bars[id] = barScreen
            // Icons stay fully opaque; only the glass plate follows the opacity setting.
            if panel.alphaValue != 1 { panel.alphaValue = 1 }
            content.apply(opacity: model.opacity)
            applyGlassTint(content, bar: barScreen, panel: panel)
            // AppKit/glass may round the applied frame again. Compare layout requests,
            // not the OS-adjusted result, so app activation cannot repeat the same resize.
            if panelFrames[id] != frame {
                // `display: false` lets AppKit coalesce the resize with the next display
                // pass; forcing a synchronous redraw per slider tick is what made the bar
                // flicker while the icon size was being dragged.
                panel.setFrame(frame, display: false, animate: false)
                panelFrames[id] = frame
                let icon = model.iconSize, created = panelCreationCount
                Logger(subsystem: "dev.local.DesktopHub", category: "Performance").info("dock layout icon=\(icon) bar=\(bar.height, format: .fixed(precision: 1))x\(bar.width, format: .fixed(precision: 1)) window=\(size.height, format: .fixed(precision: 1))x\(size.width, format: .fixed(precision: 1)) glass=\(barRect.minX, format: .fixed(precision: 1)),\(barRect.minY, format: .fixed(precision: 1)) panel_creations=\(created)")
            }
            if !p.dockAutoHide && !panel.isVisible { panel.orderFrontRegardless() }
        }
        configureLensTracking(enabled: model.magnifies)
        if PerfLog.enabled { PerfLog.since(perfStart, "dock.refresh.afterPanels") }
        startBenchmarkIfRequested()
        startPreviewBenchIfRequested()
        startSizeBenchIfRequested()
        startCursorProbeIfRequested()
        // A folder being written into fires the watcher; this call only establishes the
        // watched set and seeds the baselines.
        let watched = DockLayout.stackPaths(c.state.preferences.dockItems) + TrashFolders.urls().map(\.path)
        if watched != watchedPaths {
            watchedPaths = watched
            let readable = TrashFolders.urls().map { url in
                (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
            }
            Logger(subsystem: "dev.local.DesktopHub", category: "DockBadges")
                .debug("watch paths=\(watched.description, privacy: .public) trashReadable=\(readable.description, privacy: .public)")
        }
        folderWatch.watch(watched)
        model.refreshBadges(c.state)
        updateVisibility()
    }

    /// The plate keeps the native material.
    ///
    /// Three adaptive attempts were measured and rejected: the desktop picture's mean
    /// luminance is not the background behind the bar; capturing the bar's own rectangle
    /// with our windows excluded cannot be told apart from a hole where those windows were;
    /// and the strip above the bar could not be validated against a genuinely dark
    /// background on this machine. Rather than force a tint from an unreliable sample, the
    /// material is left alone and follows the system appearance — which is predictable.
    private func applyGlassTint(_ content: DockPanelContent, bar: NSRect, panel: NSPanel) {
        content.setTint(nil)
        content.refreshGlassStyle()
    }

    /// Presents one real hover preview without a pointer, so the preview pipeline
    /// (shell → AX enumeration → first thumbnail) can be timed the same way twice.
    /// Off unless `DESKTOPHUB_PREVIEW_BENCH` names a running bundle identifier.
    private func startPreviewBenchIfRequested() {
        guard !previewBenchStarted,
              let bundle = BenchConfig.value("DESKTOPHUB_PREVIEW_BENCH"), !bundle.isEmpty else { return }
        previewBenchStarted = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            guard let entry = self.model.entries.first(where: { $0.id == bundle && $0.running }) else {
                PerfLog.mark("preview.bench.skip", "app=\(bundle) reason=not-running")
                return
            }
            PerfLog.mark("preview.bench.show", "app=\(bundle) windows=\(entry.windowCount)")
            let start = CFAbsoluteTimeGetCurrent()
            self.model.previewAppID = entry.id
            try? await Task.sleep(for: .seconds(7))
            PerfLog.since(start, "preview.bench.end", "app=\(bundle)")
            self.model.dismissPopovers()
        }
    }

    /// Drives the icon-size setting the way the slider does — one preference update per
    /// tick, through the same `configure` → `applyPreferences` path — and reports the
    /// synchronous cost of a single tick. Off unless `DESKTOPHUB_SIZE_BENCH` is set.
    private func startSizeBenchIfRequested() {
        guard !sizeBenchStarted, BenchConfig.value("DESKTOPHUB_SIZE_BENCH") != nil,
              let c = coordinator else { return }
        sizeBenchStarted = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard self != nil else { return }
            let original = c.state.preferences.dockIconSize
            var worst = 0.0, total = 0.0
            let count = 30
            for step in 0..<count {
                let start = CACurrentMediaTime()
                c.state.update { $0.dockIconSize = 34 + Double(step % 12) * 0.5 }
                let elapsed = (CACurrentMediaTime() - start) * 1000
                worst = max(worst, elapsed); total += elapsed
                await Task.yield()
            }
            c.state.update { $0.dockIconSize = original }
            PerfLog.mark("size.benchmark", String(format: "ticks=%d avgMs=%.2f worstMs=%.2f", count, total / Double(count), worst))
        }
    }

    /// Moves the real pointer across the bar and reads back the cursor the window server
    /// resolved for each position. This is the only way to check the "cursor turns into the
    /// resize arrow" report without a human hand on the mouse. Off unless
    /// `DESKTOPHUB_CURSOR_PROBE` is set; `=legacy` restores the old cursor-rect coverage.
    private func startCursorProbeIfRequested() {
        guard !cursorProbeStarted, BenchConfig.value("DESKTOPHUB_CURSOR_PROBE") != nil else { return }
        cursorProbeStarted = true
        let legacy = BenchConfig.value("DESKTOPHUB_CURSOR_PROBE") == "legacy"
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, let bar = self.bars.values.first else { return }
            let saved = NSEvent.mouseLocation
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            let points: [(String, CGPoint)] = [
                ("glass_center", CGPoint(x: bar.midX, y: bar.midY)),
                ("glass_leading", CGPoint(x: bar.minX + 3, y: bar.midY)),
                ("glass_trailing", CGPoint(x: bar.maxX - 3, y: bar.midY)),
                ("above_bar", CGPoint(x: bar.midX, y: bar.maxY + 10)),
                ("headroom_corner", CGPoint(x: bar.minX + 3, y: bar.maxY + 10))
            ]
            for (pointName, point) in points {
                CGWarpMouseCursorPosition(CGPoint(x: point.x, y: primaryHeight - point.y))
                try? await Task.sleep(for: .milliseconds(90))
                let cursor = NSCursor.currentSystem.map(Self.cursorName) ?? "nil"
                PerfLog.mark("cursor.probe", "mode=\(legacy ? "legacy" : "fixed") point=\(pointName) cursor=\(cursor)")
            }
            CGWarpMouseCursorPosition(CGPoint(x: saved.x, y: primaryHeight - saved.y))
            PerfLog.mark("cursor.probe.end", "mode=\(legacy ? "legacy" : "fixed")")
        }
    }
    private static func cursorName(_ cursor: NSCursor) -> String {
        let known: [(String, NSCursor)] = [("arrow", .arrow), ("iBeam", .iBeam), ("pointingHand", .pointingHand),
                                          ("resizeUpDown", .resizeUpDown), ("resizeLeftRight", .resizeLeftRight),
                                          ("openHand", .openHand), ("crosshair", .crosshair)]
        for (name, candidate) in known where cursor === candidate { return name }
        // `currentSystem` hands back a cursor object, not necessarily the same instance,
        // so the image is the reliable identity here.
        if let image = cursor.image.tiffRepresentation {
            for (name, candidate) in known where candidate.image.tiffRepresentation == image { return name }
        }
        return "other(\(Int(cursor.image.size.width))x\(Int(cursor.image.size.height)))"
    }

    /// A synthetic sweep across the bar, so the bar's render cost can be measured the same
    /// way twice. It exists because `CGWarpMouseCursorPosition` in a loop is not delivered
    /// to a global event monitor, so a scripted pointer sweep measures nothing. Off unless
    /// `DESKTOPHUB_DOCK_BENCH` names a duration in seconds.
    private func startBenchmarkIfRequested() {
        guard !benchmarkStarted,
              let raw = BenchConfig.value("DESKTOPHUB_DOCK_BENCH"),
              let seconds = Double(raw), seconds > 0 else { return }
        benchmarkStarted = true
        let width = bars.values.first?.width ?? 800
        Task { @MainActor [weak self] in
            // Let launch settle first: otherwise the sweep measures app startup, not the bar.
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, self.model.magnifies else { return }
            let begin = ProcessInfo.processInfo.systemUptime
            self.lens.beginBenchmark()
            // The synthetic pointer is handed to the same frame loop the real one uses, so
            // the measurement covers exactly the code path the user sees.
            self.lens.setSyntheticPointer {
                let elapsed = ProcessInfo.processInfo.systemUptime - begin
                if elapsed > seconds { return nil }
                return ((sin(elapsed * 2) + 1) / 2) * width
            }
            self.lens.wake()
            try? await Task.sleep(for: .seconds(seconds + 0.6))
            self.lens.setSyntheticPointer(nil)
            self.lens.summariseBenchmark()
        }
    }

    /// Feeds the lens the pointer position along each bar. A global monitor is enough —
    /// the pointer is read in screen coordinates and mapped into each panel's own space,
    /// so no Accessibility permission and no first-responder state are involved.
    private func configureLensTracking(enabled: Bool) {
        // The frame loop asks for the pointer and the geometry; the monitor only wakes it.
        // That keeps sampling and rendering on the same clock.
        lens.sampleMetrics = { [weak self] in self?.model.metrics ?? DockMetrics(iconSize: 44) }
        lens.samplePointer = { [weak self] in self?.currentBarPointer() }
        if enabled, lensMonitor == nil {
            let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseUp, .rightMouseUp]
            lensMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
                MainActor.assumeIsolated { self?.lens.wake() }
            }
            lensLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                MainActor.assumeIsolated { self?.lens.wake() }
                return event
            }
        } else if !enabled, let lensMonitor {
            NSEvent.removeMonitor(lensMonitor)
            self.lensMonitor = nil
            if let lensLocalMonitor { NSEvent.removeMonitor(lensLocalMonitor); self.lensLocalMonitor = nil }
            lens.samplePointer = nil
            lens.sampleMetrics = nil
            lens.reset()
        }
    }

    /// Where the pointer is along the bar's main axis, in the bar's own coordinates.
    /// A global monitor is enough: the pointer is read in screen coordinates and mapped
    /// into each bar's rect, so no Accessibility permission and no first-responder state
    /// are involved.
    private func currentBarPointer() -> Double? {
        guard model.magnifies, model.draggingID == nil else { return nil }
        let point = NSEvent.mouseLocation
        for (id, bar) in bars {
            guard panels[id]?.isVisible == true else { continue }
            guard DockInteractionGeometry.iconBand(bar: bar, iconSize: model.iconSize, vertical: model.vertical, reflections: model.reflections).contains(point) else { continue }
            let local = model.vertical ? bar.maxY - point.y : point.x - bar.minX
            return Double(max(0, min(model.vertical ? bar.height : bar.width, local)))
        }
        return nil
    }
    func workArea(atQuartz point: CGPoint) -> CGRect? {
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let appKitPoint = CGPoint(x: point.x, y: primary - point.y)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(appKitPoint) }) else { return nil }
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let bar = coordinator?.state.enabled(.dock) == true ? id.flatMap { bars[$0] } : nil
        return WindowWorkArea.available(visible: screen.visibleFrame, dock: bar, edge: coordinator?.state.preferences.dockEdge ?? "bottom")
    }

    func pointerIsOverApp(_ appID: String) -> Bool {
        guard model.draggingID == nil,
              let index = model.slots.firstIndex(where: { if case .app(let id) = $0.kind { return id == appID }; return false }),
              index < model.centers.count else { return false }
        let point = NSEvent.mouseLocation
        let center = model.centers[index]
        let scale = model.magnifies ? lens.lens.scale(center: center, metrics: model.metrics) : 1
        let shift = model.magnifies ? lens.lens.displacement(center: center, separators: model.separatorCenters, metrics: model.metrics) : 0
        for (id, bar) in bars where panels[id]?.isVisible == true {
            // Staying inside the real band is required even while the art grows
            // into transparent headroom above it.
            guard DockInteractionGeometry.iconBand(bar: bar, iconSize: model.iconSize, vertical: model.vertical, reflections: model.reflections).contains(point) else { continue }
            let axis = model.vertical ? bar.maxY - point.y : point.x - bar.minX
            if abs(axis - center - shift) <= model.iconSize * scale / 2 { return true }
        }
        return false
    }

    private func configureVisibilityMonitoring(enabled: Bool) {
        if enabled, globalMonitor == nil {
            let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseUp, .rightMouseUp]
            // AppKit delivers both local and global monitor handlers on the main thread.
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleVisibilityUpdate() }
            }
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.scheduleVisibilityUpdate()
                    self?.finishCursorUpdate(for: event)
                }; return event
            }
        } else if !enabled {
            if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
            if let localMonitor { NSEvent.removeMonitor(localMonitor) }
            globalMonitor = nil; localMonitor = nil
            visibilityTask?.cancel(); visibilityTask = nil; hideTask?.cancel(); hideTask = nil; visibility = [:]
        }
    }
    /// SwiftUI's descendants may change the cursor after local event monitors.
    /// Finish only our panel's mouse event on the next run-loop turn; no timer,
    /// no cursor changes over other applications, menus, or active drags.
    private func finishCursorUpdate(for event: NSEvent) {
        guard event.type == .mouseMoved, !cursorResetScheduled, let window = event.window,
              panels.values.contains(where: { $0 === window }) else { return }
        cursorResetScheduled = true
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self else { return }
            self.cursorResetScheduled = false
            guard let window, window.isVisible, self.model.draggingID == nil,
                  self.menuTrackingDepth == 0, NSEvent.pressedMouseButtons == 0,
                  self.panels.values.contains(where: { $0 === window }),
                  self.panels.values.contains(where: { $0.frame.contains(NSEvent.mouseLocation) }) else { return }
            NSCursor.arrow.set()
        }
    }
    private func scheduleVisibilityUpdate() {
        guard coordinator?.state.preferences.dockAutoHide == true, visibilityTask == nil else { return }
        visibilityTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            self?.visibilityTask = nil; self?.updateVisibility()
        }
    }
    private func updateVisibility() {
        guard let c = coordinator, c.state.preferences.dockAutoHide else { return }
        let point = NSEvent.mouseLocation
        let now = ProcessInfo.processInfo.systemUptime
        var deadline: TimeInterval?
        for (id, panel) in panels {
            let active = bars[id] ?? panel.frame
            let reveal = active.insetBy(dx: -8, dy: -8).contains(point) || model.hasActiveInteraction || menuTrackingDepth > 0 || (panel.isVisible && NSEvent.pressedMouseButtons != 0)
            var policy = visibility[id] ?? DockVisibility(visible: panel.isVisible)
            policy.update(reveal: reveal, now: now); visibility[id] = policy
            if policy.visible && !panel.isVisible { panel.orderFrontRegardless() }
            else if !policy.visible && panel.isVisible { panel.orderOut(nil) }
            if let pending = policy.hideAt { deadline = min(deadline ?? pending, pending) }
        }
        if let deadline, hideTask == nil {
            hideTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(max(0.001, deadline - now))) } catch { return }
                self?.hideTask = nil; self?.updateVisibility()
            }
        } else if deadline == nil { hideTask?.cancel(); hideTask = nil }
    }
    private func stopVisibilityMonitoring() {
        configureVisibilityMonitoring(enabled: false)
        menuTrackingDepth = 0
    }
    func stop() {
        cursorWatch.stop()
        refreshTask?.cancel(); refreshTask = nil; model.stop()
        folderWatch.stop(); applicationBadges.stop(); model.applicationBadges = [:]
        stopVisibilityMonitoring()
        configureLensTracking(enabled: false)
        screenFollow?.cancel(); screenFollow = nil; hiddenSystemDockEdge = nil
        panels.values.forEach { $0.close() }; panels = [:]; panelFrames = [:]; bars = [:]; laidOutVisible = [:]
        coordinator?.windows.cancelActivation()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }; if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        for (center, observer) in observers { center.removeObserver(observer) }; observers = []
        for (center, observer) in distributedObservers { center.removeObserver(observer) }; distributedObservers = []
        subscriptions.removeAll()
        globalMonitor = nil; localMonitor = nil
        // Re-enabling the module has to go through the full setup again.
        started = false
        model.invalidateRunningApps()
    }
}
