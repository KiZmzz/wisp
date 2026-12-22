import SwiftUI
import Combine
import HubCore
import OSLog

struct DockEntry: Identifiable, Equatable {
    let app: InstalledApp
    let running: Bool
    let active: Bool
    let windowCount: Int
    var id: String { app.id }
}

/// One cell of the bar, in render order. The model builds this list and the view renders
/// it, so the lens can be handed each cell's centre without measuring anything at runtime.
enum DockSlotKind: Equatable {
    case launcher
    case scenes
    case app(String)
    case stack(String)
    case spacer(DockSpacer)
    case separator
    case minimized(String)
    case trash
    case settings

    /// Separators and spacers move with the lens but never grow.
    var scalesWithLens: Bool {
        if case .separator = self { return false }
        if case .spacer = self { return false }
        return true
    }
    var isSeparator: Bool { if case .separator = self { return true }; return false }
}

struct DockSlot: Identifiable, Equatable {
    let id: String
    let kind: DockSlotKind
    /// Geometry only: a width of `flex * iconSize + fixed`, so `DockFit` can solve for the
    /// icon size that makes the whole bar fit.
    let slot: DockBarSlot
}

/// Snapshot running apps once per workspace change, not once per icon/body evaluation.
@MainActor final class DockModel: ObservableObject {
    @Published private(set) var scenes: [DockScene] = []
    @Published private(set) var activeSceneID: UUID?
    @Published private(set) var entries: [DockEntry] = []
    @Published private(set) var stacks: [DockStack] = []
    /// Optional separate group for minimized windows.
    @Published private(set) var minimized: [HubWindow] = []
    @Published private(set) var items: [DockItem] = []
    private var itemOrder: [String] = []
    @Published private(set) var showsTrash = true
    @Published private(set) var showsMinimized = false
    /// The size the bar actually draws at. `DockFit` lowers this below the user's setting
    /// when the bar would otherwise overflow its display, so nothing is ever clipped.
    @Published private(set) var iconSize = 44.0
    /// What the user asked for, before fitting.
    @Published private(set) var preferredIconSize = 44.0
    /// True when `iconSize` is below the setting because the bar had to shrink to fit.
    @Published private(set) var isFitted = false
    @Published private(set) var overflows = false
    @Published private(set) var vertical = false
    @Published private(set) var launcherEnabled = true
    @Published private(set) var english = false
    @Published private(set) var slots: [DockSlot] = []
    @Published private(set) var centers: [Double] = []
    @Published private(set) var separatorCenters: [Double] = []
    @Published private(set) var metrics = DockMetrics(iconSize: 44)
    @Published private(set) var spacing = DockBarLayout.spacing
    @Published private(set) var hoverEffect = "magnify"
    @Published private(set) var opacity = 1.0
    @Published private(set) var borderWidth = 0.0
    @Published private(set) var reflections = false
    @Published private(set) var locked = false
    @Published private(set) var indicator = "dot"
    /// New entries per stack folder, for the tile badge. Same idea as PrimoDock's
    /// `DownloadsWatcher.newCount`, and cleared when the stack is opened.
    @Published private(set) var stackCounts: [String: Int] = [:]
    @Published var applicationBadges: [String: String] = [:]
    /// `TrashWatcher.isFull`, plus the state PrimoDock does not have: `unreadable`, for
    /// when macOS has not granted Full Disk Access and we simply cannot see inside the bin.
    @Published private(set) var trashState: TrashState = .unreadable
    var previewHover = DockPreviewHover()
    @Published var previewAppID: String? { didSet { if oldValue != previewAppID { previewHover.presentationChanged() } } }
    @Published var stackID: String?
    @Published var dragShifts: [String: Double] = [:]
    @Published var draggingID: String? { didSet { if oldValue != draggingID { dragShifts = [:] } } }
    private var stackPaths: [String]?
    private var stackTask: Task<Void, Never>?
    private var fallbackApps: [String: InstalledApp] = [:]
    private var badgeTask: Task<Void, Never>?
    /// `NSWorkspace.runningApplications` is a synchronous cross-process query that costs
    /// 5–15 ms. `update` runs on every window/space/activation notification, so the list
    /// is cached and only re-read when the workspace says something changed.
    private var runningSnapshot: [NSRunningApplication] = []
    private var runningSnapshotValid = false
    /// When the badge/Trash snapshot last ran. The watcher already covers real changes;
    /// this only stops the same disk scan from repeating on every bar refresh.
    private var badgesRefreshedAt = Date.distantPast
    private var badgePaths: [String] = []
    var hasOpenPopover: Bool { previewAppID != nil || stackID != nil }
    var hasActiveInteraction: Bool { hasOpenPopover || draggingID != nil }
    var magnifies: Bool { hoverEffect != "none" && metrics.magnifies }
    /// Height of one tile, and of the glass around them. Derived from the same helpers
    /// `DockMetrics.barHeight` uses, so the two can never drift apart.
    var tileHeight: Double { DockBarLayout.tileHeight(iconSize: iconSize, reflections: reflections) }
    var barHeight: Double { metrics.barHeight }
    /// How far above the bar a magnified icon reaches. The panel has to be this much
    /// taller, or the grown icon is clipped by the window edge.
    var headroom: Double { max(0, metrics.windowHeight - metrics.barHeight - metrics.bottomMargin) }
    /// How far the lens pushes the outermost tile past the end of the bar.
    ///
    /// The displacement saturates at `(ratio - 1) * reachPoints / 2`, which is half the
    /// extra width the magnified cluster needs — so it is exactly the room the window has
    /// to leave on each side. Without it the first and last tiles are cut off by the
    /// window edge the moment the pointer comes near them.
    var lensMargin: Double {
        guard magnifies else { return 0 }
        return ceil(DockMagnification.displacement(distance: .infinity, metrics: metrics))
    }
    func entry(_ id: String) -> DockEntry? { entries.first { $0.id == id } }
    func window(_ id: String) -> HubWindow? { minimized.first { $0.id == id } }

    /// Called from the workspace notifications the bar already observes. Without this the
    /// cached list would go stale after a launch or quit.
    func invalidateRunningApps() { runningSnapshotValid = false }

    private func currentRunningApps() -> [NSRunningApplication] {
        if runningSnapshotValid { return runningSnapshot }
        runningSnapshot = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier
        }
        runningSnapshotValid = true
        return runningSnapshot
    }

    func update(_ state: HubState, availableLength: Double) {
        let perfStart = PerfLog.enabled ? CFAbsoluteTimeGetCurrent() : 0
        defer { if PerfLog.enabled { PerfLog.since(perfStart, "dock.model.update", "items=\(state.preferences.dockItems.count) windows=\(state.windows.count)") } }
        let running = currentRunningApps()
        let runningByID = Dictionary(running.compactMap { app in app.bundleIdentifier.map { ($0, app) } }, uniquingKeysWith: { first, _ in first })
        for app in running {
            guard let url = app.bundleURL, let id = app.bundleIdentifier else { continue }
            if state.appIndex[id] == nil, fallbackApps[id] == nil {
                fallbackApps[id] = InstalledApp(id: id, name: app.localizedName ?? url.lastPathComponent, url: url)
            }
        }
        fallbackApps = fallbackApps.filter { runningByID[$0.key] != nil }

        let pinned = DockLayout.appIDs(state.preferences.dockItems)
        var apps = pinned.compactMap { id -> InstalledApp? in
            if let known = state.appIndex[id] ?? fallbackApps[id] { return known }
            // A pin from the system Dock can arrive before the catalog has seen that bundle.
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            let entry = InstalledApp(id: id, name: FileManager.default.displayName(atPath: url.path), url: url)
            fallbackApps[id] = entry
            return entry
        }
        var known = Set(apps.map(\.id))
        for app in running {
            guard let url = app.bundleURL else { continue }
            let id = app.bundleIdentifier ?? url.path
            if known.insert(id).inserted {
                let entry = state.appIndex[id] ?? fallbackApps[id] ?? InstalledApp(id: id, name: app.localizedName ?? url.lastPathComponent, url: url)
                fallbackApps[id] = entry; apps.append(entry)
            }
        }
        let ranks = Dictionary(state.preferences.dockAppOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        apps = apps.enumerated().sorted {
            let a = ranks[$0.element.id] ?? Int.max, b = ranks[$1.element.id] ?? Int.max
            return a == b ? $0.offset < $1.offset : a < b
        }.map(\.element)
        let counts = Dictionary(grouping: state.windows, by: \.bundleID).mapValues(\.count)
        let next = apps.map { DockEntry(app: $0, running: runningByID[$0.id] != nil, active: runningByID[$0.id]?.isActive == true, windowCount: counts[$0.id] ?? 0) }
        if entries != next { entries = next }
        if let previewAppID, !next.contains(where: { $0.id == previewAppID && $0.running }) { self.previewAppID = nil }

        let paths = DockLayout.stackPaths(state.preferences.dockItems)
        if stackPaths != paths {
            if let stackID, !paths.contains(stackID) { self.stackID = nil }
            stackPaths = paths; stackTask?.cancel()
            stacks = paths.map(DockStack.init(path:))
            stackTask = Task { [weak self] in
                let resolved = await Task.detached(priority: .utility) {
                    DockStackReader.resolve(paths) { path in
                        var directory: ObjCBool = false
                        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
                    }
                }.value
                guard !Task.isCancelled, let self else { return }
                if let id = self.stackID, !resolved.contains(where: { $0.id == id }) { self.stackID = nil }
                if self.stacks != resolved { self.stacks = resolved }
            }
        }
        if items != state.preferences.dockItems { items = state.preferences.dockItems }
        let nextMinimized = state.preferences.dockShowsMinimized ? Array(state.windows.filter(\.minimized).prefix(6)) : []
        if minimized.map(\.id) != nextMinimized.map(\.id) || minimized.map(\.title) != nextMinimized.map(\.title) { minimized = nextMinimized }
        if showsTrash != state.preferences.dockShowsTrash { showsTrash = state.preferences.dockShowsTrash }
        if showsMinimized != state.preferences.dockShowsMinimized { showsMinimized = state.preferences.dockShowsMinimized }
        if preferredIconSize != state.preferences.dockIconSize { preferredIconSize = state.preferences.dockIconSize }
        let upright = state.preferences.dockEdge != "bottom"
        if vertical != upright { vertical = upright }
        if launcherEnabled != state.enabled(.launcher) { launcherEnabled = state.enabled(.launcher) }
        if english != state.english { english = state.english }

        let p = state.preferences
        itemOrder = p.dockItemOrder
        if scenes != p.dockScenes { scenes = p.dockScenes }
        if activeSceneID != p.activeDockSceneID { activeSceneID = p.activeDockSceneID }
        let nextMetrics = p.dockMetrics
        if metrics != nextMetrics { metrics = nextMetrics }
        if spacing != nextMetrics.iconSpacing { spacing = nextMetrics.iconSpacing }
        if hoverEffect != p.dockHoverEffect { hoverEffect = p.dockHoverEffect }
        if opacity != p.dockOpacity { opacity = max(0.2, min(1, p.dockOpacity)) }
        if borderWidth != p.dockBorderWidth { borderWidth = max(0, min(4, p.dockBorderWidth)) }
        if reflections != p.dockReflections { reflections = p.dockReflections }
        if locked != p.dockLocked { locked = p.dockLocked }
        if indicator != p.dockIndicator { indicator = p.dockIndicator }
        rebuildSlots(availableLength: availableLength, base: nextMetrics)
    }

    /// The bar, in order: Launchpad, the user's items (apps, spacers, stacks), then any
    /// running app that is not pinned, then the minimized group, Trash and Settings.
    ///
    /// Slots carry how they scale with the icon size rather than a fixed width, so the
    /// icon size can be solved for afterwards: `DockFit` shrinks the bar until it fits the
    /// display instead of letting it overflow and be clipped at both ends.
    private func rebuildSlots(availableLength: Double, base: DockMetrics) {
        let liveStacks = Set(stacks.map(\.path))
        let entryIDs = Set(entries.map(\.id))
        var placedApps = Set<String>()
        var hasFileBoundary = false
        var layout: [DockBarSlot] = []
        var kinds: [DockSlotKind] = []
        func add(_ slot: DockBarSlot, _ kind: DockSlotKind) {
            layout.append(slot); kinds.append(kind)
        }
        if !scenes.isEmpty { add(.tile("scenes"), .scenes) }
        if launcherEnabled { add(.tile("launcher"), .launcher) }
        let ordered = DockLayout.presented(items, appIDs: entries.map(\.id), order: itemOrder)
        for item in ordered {
            switch item.kind {
            case .app:
                guard entryIDs.contains(item.value) else { continue }
                placedApps.insert(item.value)
                add(.tile(item.id), .app(item.value))
            case .stack:
                guard liveStacks.contains(item.value) else { continue }
                if !hasFileBoundary && !placedApps.isEmpty {
                    if case .spacer = kinds.last {} else { add(.separator("files-separator"), .separator) }
                    hasFileBoundary = true
                }
                add(.tile(item.id), .stack(item.value))
            case .spacer:
                guard let spacer = item.spacer else { continue }
                add(.spacer(item.id, spacer), .spacer(spacer))
            }
        }
        for entry in entries where !placedApps.contains(entry.id) {
            add(.tile("run:" + entry.id), .app(entry.id))
        }
        if !minimized.isEmpty {
            add(.separator("minimized-separator"), .separator)
            for window in minimized { add(.tile("min:" + window.id), .minimized(window.id)) }
        }
        if showsTrash { add(.tile("trash"), .trash) }
        add(.tile("settings"), .settings)

        let fitted = DockFit.fittedIconSize(
            slots: layout, available: availableLength, preferred: preferredIconSize,
            spacing: base.iconSpacing, leading: DockBarLayout.padding
        )
        let nextMetrics = base.fitted(iconSize: fitted)
        let wasFitted = fitted < preferredIconSize - 0.01

        let result = zip(layout, kinds).map { DockSlot(id: $0.id, kind: $1, slot: $0) }
        let centers = DockBarLayout.centers(layout, iconSize: fitted, spacing: base.iconSpacing)
        let separators = DockBarLayout.separatorCenters(layout, iconSize: fitted, spacing: base.iconSpacing)
        let length = DockBarLayout.length(layout, iconSize: fitted, spacing: base.iconSpacing)

        if overflows != (length > availableLength + 0.5) { overflows = length > availableLength + 0.5 }
        if iconSize != fitted { iconSize = fitted }
        if isFitted != wasFitted { isFitted = wasFitted }
        if metrics != nextMetrics { metrics = nextMetrics }
        if slots != result {
            slots = result
            // Logged only when the layout actually changes, so this stays a diagnostic
            // rather than a per-frame log.
            Logger(subsystem: "dev.local.DesktopHub", category: "DockLens")
                .debug("bar slots=\(result.count) length=\(length, format: .fixed(precision: 1)) icon=\(fitted, format: .fixed(precision: 1)) preferred=\(self.preferredIconSize, format: .fixed(precision: 1)) fitted=\(wasFitted, privacy: .public) spacing=\(self.spacing, format: .fixed(precision: 1)) magnify=\(self.magnifies, privacy: .public)")
        }
        if self.centers != centers { self.centers = centers }
        if separatorCenters != separators { self.separatorCenters = separators }
    }

    /// The glass itself.
    func barSize(available: CGSize) -> CGSize {
        let content = DockBarLayout.length(slots.map(\.slot), iconSize: iconSize, spacing: spacing)
        // The window carries `lensMargin` on both ends of the main axis, so the bar itself
        // gets what is left.
        let limit = max(1, (vertical ? available.height : available.width) - 2 * lensMargin)
        if vertical { return CGSize(width: barHeight, height: min(content, limit)) }
        return CGSize(width: min(content, limit), height: barHeight)
    }
    /// The window: the bar, plus transparent room for the lens along the main axis and a
    /// magnified icon's growth across it.
    func windowSize(available: CGSize) -> CGSize {
        let bar = barSize(available: available)
        if vertical { return CGSize(width: bar.width + headroom, height: bar.height + 2 * lensMargin) }
        return CGSize(width: bar.width + 2 * lensMargin, height: bar.height + metrics.bottomMargin + headroom)
    }
    /// Recomputes the stack badges and the Trash state, off the main thread.
    ///
    /// A stack that has never been opened gets its baseline written on first sight, so a
    /// freshly added folder does not immediately claim that everything in it is new.
    func refreshBadges(_ state: HubState, force: Bool = false) {
        let paths = DockLayout.stackPaths(state.preferences.dockItems)
        // The folder watcher and the Trash watcher already cover real changes. Repeating
        // the same directory scan on every bar refresh only adds background I/O, so an
        // unchanged path set is re-read at most once every 1.5 s unless someone forces it.
        if !force, badgeTask != nil || (paths == badgePaths && Date().timeIntervalSince(badgesRefreshedAt) < 1.5) { return }
        badgePaths = paths
        badgesRefreshedAt = Date()
        var seen = state.preferences.dockStackSeen
        let now = Date()
        var seeded = false
        for path in paths where seen[path] == nil { seen[path] = now; seeded = true }
        if seeded { state.update { $0.dockStackSeen = seen } }
        let showsCount = state.preferences.dockShowsStackCount
        badgeTask?.cancel()
        badgeTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> ([String: Int], TrashState) in
                var counts: [String: Int] = [:]
                if showsCount {
                    for path in paths {
                        guard let since = seen[path] else { continue }
                        let count = DockStackReader.newCount(of: DockStack(path: path), since: since)
                        if count > 0 { counts[path] = count }
                    }
                }
                return (counts, TrashFolders.state())
            }.value
            guard !Task.isCancelled, let self else { return }
            self.badgeTask = nil
            self.badgesRefreshedAt = Date()
            let changed = self.stackCounts != result.0 || self.trashState != result.1
            if self.stackCounts != result.0 { self.stackCounts = result.0 }
            if self.trashState != result.1 { self.trashState = result.1 }
            if changed {
                Logger(subsystem: "dev.local.DesktopHub", category: "DockBadges")
                    .debug("badges counts=\(result.0.description, privacy: .public) trash=\(String(describing: result.1), privacy: .public)")
            }
        }
    }
    /// Opening a stack is what clears its badge.
    func markStackOpened(_ path: String, state: HubState) {
        state.update { $0.dockStackSeen[path] = Date() }
        if stackCounts[path] != nil { stackCounts[path] = nil }
    }
    func refreshNow(_ state: HubState) { refreshBadges(state, force: true) }
    func previewDrag(target: String, after: Bool) {
        guard let draggingID else { return }
        func matches(_ slot: DockSlot, _ id: String) -> Bool {
            if slot.id == id { return true }
            if case .app(let appID) = slot.kind { return appID == id || "app:" + appID == id }
            return false
        }
        guard let source = slots.firstIndex(where: { matches($0, draggingID) }),
              let targetIndex = slots.firstIndex(where: { matches($0, target) }) else { return }
        // Only the items the drag can actually reorder take part. Launcher, scenes, Trash
        // and Settings are fixed, so they must not slide out of the way — a moving Trash
        // tile is what made the insertion indicator disagree with the final order.
        let shifts = DockInteractionGeometry.movableDragShifts(
            movable: slots.map { Self.isMovable($0.kind) },
            widths: slots.map { $0.slot.width(iconSize: iconSize) },
            source: source, targetIndex: targetIndex, after: after, spacing: spacing)
        var next: [String: Double] = [:]
        for (index, offset) in shifts { next[slots[index].id] = offset }
        if dragShifts != next { dragShifts = next }
    }
    private static func isMovable(_ kind: DockSlotKind) -> Bool {
        switch kind {
        case .app, .stack, .spacer: return true
        default: return false
        }
    }
    func isDragged(_ slot: DockSlot) -> Bool {
        guard let draggingID else { return false }
        if draggingID == slot.id { return true }
        if case .app(let id) = slot.kind { return draggingID == id || draggingID == "app:" + id }
        return false
    }
    func dismissPopovers() { previewHover.reset(); previewAppID = nil; stackID = nil }
    func stop() {
        stackTask?.cancel(); stackTask = nil; badgeTask?.cancel(); badgeTask = nil
        stackPaths = nil; draggingID = nil
        dismissPopovers()
        slots = []; centers = []; separatorCenters = []
    }
}

struct DockView: View {
    let coordinator: HubCoordinator
    @ObservedObject var model: DockModel
    /// Deliberately not `@ObservedObject`: if the bar observed the lens, every frame of
    /// the animation would rebuild the whole HStack, the ScrollView and all 20-odd tiles.
    /// Only `LensTile` observes it, so a frame re-applies two modifiers per tile and
    /// nothing else.
    let lens: DockLensController
    private var barEdge: String { coordinator.state.preferences.dockEdge }

    var body: some View {
        // The window is bigger than the bar: taller for the magnified icon, wider for the
        // lens' outward push. The content has to be inset by exactly that much, or the
        // tiles sit `lensMargin` to the left of the glass — which is what put the Launchpad
        // tile out on the wallpaper — and the lens then magnifies the wrong icon, because
        // its centres are measured from the bar's leading edge.
        VStack(spacing: 0) {
            if !model.vertical { Spacer(minLength: 0) }
            Group {
                if model.overflows {
                    ScrollView(model.vertical ? .vertical : .horizontal, showsIndicators: false) { iconRow }
                } else { iconRow }
            }
            .frame(height: model.vertical ? nil : model.barHeight)
            .frame(width: model.vertical ? model.barHeight : nil)
            // A magnified tile grows past the bar, and the lens also pushes the outermost
            // tiles sideways. Without this the scroll view clips both.
            .scrollClipDisabled()
            if model.vertical { Spacer(minLength: 0) }
        }
        .padding(model.vertical ? EdgeInsets(top: model.lensMargin, leading: 0,
                                             bottom: model.lensMargin, trailing: 0)
                                : EdgeInsets(top: 0, leading: model.lensMargin,
                                             bottom: model.metrics.bottomMargin, trailing: model.lensMargin))
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: model.vertical ? (barEdge == "right" ? .trailing : .leading) : .bottom)
        // Native DockPanelContent handles icon gaps as well as padding, using
        // the same insertion router as the individual icon handles.
        .overlay {
            if model.borderWidth > 0 {
                RoundedRectangle(cornerRadius: model.metrics.cornerRadius)
                    .stroke(Color.primary.opacity(0.28), lineWidth: model.borderWidth).padding(1)
            }
        }
        .transaction { $0.animation = nil }
    }

    private var iconRow: some View {
        let layout = model.vertical ? AnyLayout(VStackLayout(spacing: model.spacing)) : AnyLayout(HStackLayout(spacing: model.spacing))
        return layout {
            ForEach(Array(model.slots.enumerated()), id: \.element.id) { index, slot in slotView(slot, index: index) }
        }.padding(DockBarLayout.padding)
            .animation(.spring(response: 0.20, dampingFraction: 0.88), value: model.slots.map(\.id))
    }

    private var scaleAnchor: UnitPoint {
        switch coordinator.state.preferences.dockEdge {
        case "left": return model.vertical ? .trailing : .bottom
        case "right": return model.vertical ? .leading : .bottom
        default: return model.vertical ? .trailing : .bottom
        }
    }

    @ViewBuilder private func slotView(_ slot: DockSlot, index: Int) -> some View {
        // The preview anchor stays in the resting slot. The lens scale and shift wrap only
        // the artwork: a pointer sliding across one icon must not drag the popover with it.
        ZStack {
            if case .app(let id) = slot.kind, let entry = model.entry(id) {
                DockStablePreview(entry: entry, coordinator: coordinator, model: model)
            } else if case .stack(let path) = slot.kind,
                      let stack = model.stacks.first(where: { $0.path == path }) {
                DockStackAnchor(stack: stack, coordinator: coordinator, model: model)
            }
            LensTile(
                lens: lens,
                enabled: model.magnifies && model.draggingID == nil,
                scalable: slot.kind.scalesWithLens,
                center: index < model.centers.count ? model.centers[index] : 0,
                separators: model.separatorCenters,
                metrics: model.metrics,
                vertical: model.vertical,
                anchor: scaleAnchor,
                content: slotContent(slot)
            )
        }
        .opacity(model.isDragged(slot) ? 0.18 : 1)
        .offset(x: model.vertical ? 0 : (model.dragShifts[slot.id] ?? 0), y: model.vertical ? -(model.dragShifts[slot.id] ?? 0) : 0)
        .animation(.spring(response: 0.20, dampingFraction: 0.88), value: model.dragShifts[slot.id] ?? 0)
        .animation(.easeOut(duration: 0.12), value: model.isDragged(slot))
    }

    @ViewBuilder private func slotContent(_ slot: DockSlot) -> some View {
        switch slot.kind {
        case .launcher: launcherButton
        case .scenes: scenesButton
        case .app(let id): appTile(id)
        case .stack(let path): stackTile(path)
        case .spacer(let spacer): spacerTile(slot, spacer: spacer)
        case .separator: separator
        case .minimized(let id): minimizedTile(id)
        case .trash: trashTile
        case .settings: settingsButton
        }
    }

    private var scenesButton: some View {
        Menu {
            ForEach(model.scenes) { scene in
                Button {
                    model.dismissPopovers()
                    coordinator.state.update { $0.selectDockScene(scene.id) }
                } label: {
                    if scene.id == model.activeSceneID { Label(scene.name, systemImage: "checkmark") }
                    else { Text(scene.name) }
                }
            }
            Divider()
            Button(model.english ? "Manage scenes…" : "管理场景…") { coordinator.showMain(module: .dock) }
        } label: {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: model.iconSize * 0.45))
                .frame(width: model.iconSize, height: model.iconSize)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: model.iconSize, height: model.tileHeight)
            .help((model.english ? "Scene: " : "场景：") + (model.scenes.first { $0.id == model.activeSceneID }?.name ?? ""))
    }

    private var launcherButton: some View {
        Button { coordinator.showLauncher() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: model.iconSize * 0.22, style: .continuous)
                    .fill(LinearGradient(colors: [Color.accentColor, Color.accentColor.opacity(0.72)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "square.grid.3x3.fill")
                    .font(.system(size: model.iconSize * 0.43, weight: .semibold)).foregroundStyle(.white)
            }
            .frame(width: model.iconSize * 0.84, height: model.iconSize * 0.84)
            .frame(width: model.iconSize, height: model.iconSize)
            .reflected(model.reflections, size: model.iconSize)
        }
        .buttonStyle(.plain)
        .help(model.english ? "Launchpad" : "启动台")
        .contextMenu {
            Button(model.english ? "Open Launchpad" : "打开启动台") { coordinator.showLauncher() }
            Button(model.english ? "App bar settings…" : "应用栏设置…") { coordinator.showMain(module: .dock) }
        }
        .frame(width: model.iconSize, height: model.tileHeight)
    }

    private var settingsButton: some View {
        Button { coordinator.showMain(module: .dock) } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: model.iconSize * 0.4))
                .frame(width: model.iconSize, height: model.iconSize)
                .reflected(model.reflections, size: model.iconSize)
        }
        .buttonStyle(.plain)
        .help(model.english ? "Settings" : "设置")
        .frame(width: model.iconSize, height: model.tileHeight)
    }

    private var separator: some View {
        DockDividerRule(iconSize: model.iconSize, tileHeight: model.tileHeight,
                        width: DockBarLayout.dividerWidth, vertical: model.vertical)
    }

    @ViewBuilder private func appTile(_ id: String) -> some View {
        if let entry = model.entry(id) {
            DockAppIcon(entry: entry, coordinator: coordinator, model: model)
        } else {
            Color.clear.frame(width: model.iconSize, height: model.tileHeight)
        }
    }

    @ViewBuilder private func stackTile(_ path: String) -> some View {
        if let stack = model.stacks.first(where: { $0.path == path }) {
            DockStackIcon(stack: stack, coordinator: coordinator, model: model)
        } else {
            Color.clear.frame(width: model.iconSize, height: model.tileHeight)
        }
    }

    @ViewBuilder private func minimizedTile(_ id: String) -> some View {
        if let window = model.window(id) {
            DockMinimizedIcon(window: window, coordinator: coordinator, model: model)
        } else {
            Color.clear.frame(width: model.iconSize, height: model.tileHeight)
        }
    }

    /// A visible rule, with a stable native drag handle around it.
    private func spacerTile(_ slot: DockSlot, spacer: DockSpacer) -> some View {
        let width = max(1, spacer.width(iconSize: model.iconSize))
        return DockDividerRule(iconSize: model.iconSize, tileHeight: model.tileHeight,
                               width: width, vertical: model.vertical)
        .overlay {
            DockItemHandle(itemID: slot.id, iconSize: model.iconSize, vertical: model.vertical, router: coordinator.dock, locked: model.locked,
                label: model.english ? "Divider" : "分隔线",
                dragging: { active in model.draggingID = active ? slot.id : (model.draggingID == slot.id ? nil : model.draggingID) },
                targeted: { active, after in if active { model.previewDrag(target: slot.id, after: after) } },
                accept: { providers, after in
                    DockDrop.accept(providers, coordinator: coordinator, before: slot.id, openWith: nil, after: after)
                },
                move: { id, after in
                    coordinator.state.placeDockPayload(id, before: slot.id, after: after)
                })
        }
        .frame(width: model.vertical ? model.iconSize : width, height: model.vertical ? width : model.tileHeight)
        .help(model.english ? "Divider — drag to move, right-click to remove" : "分隔线 — 可拖动，右键移除")
        .contextMenu {
            Button(model.english ? "Remove divider" : "移除分隔线") {
                coordinator.state.removeDockItem(id: slot.id)
            }
        }
    }

    private var trashTile: some View {
        DockTrashIcon(coordinator: coordinator, model: model)
    }
}

/// The same centered rule is used by automatic and draggable dividers. Its
/// reserved width must agree with DockBarSlot on both horizontal and side bars.
private struct DockDividerRule: View {
    let iconSize: Double
    let tileHeight: Double
    let width: Double
    let vertical: Bool
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.25))
            .frame(width: vertical ? iconSize * 0.65 : 1,
                   height: vertical ? 1 : iconSize * 0.65)
            .frame(width: vertical ? iconSize : width, height: vertical ? width : tileHeight)
    }
}

/// Applies the lens to one cell: grow it, and push it aside so the grown icons do not
/// overlap. Separators and spacers shift with their neighbours but never scale.
///
/// The content is a stored value, not a closure, so re-evaluating this view on every frame
/// re-applies two geometry modifiers to an unchanged subtree instead of rebuilding it.
private struct LensTile<Content: View>: View {
    @ObservedObject var lens: DockLensController
    let enabled: Bool
    let scalable: Bool
    let center: Double
    let separators: [Double]
    let metrics: DockMetrics
    let vertical: Bool
    let anchor: UnitPoint
    let content: Content

    var body: some View {
        let scale = enabled && scalable ? lens.lens.scale(center: center, metrics: metrics) : 1
        let shift = enabled ? lens.lens.displacement(center: center, separators: separators, metrics: metrics) : 0
        content
            .scaleEffect(scale, anchor: anchor)
            .offset(x: vertical ? 0 : shift, y: vertical ? shift : 0)
    }
}

/// A mirror image under each icon. PrimoDock draws its reflection by sampling the icon in
/// rows; mirroring the whole image behind a fading gradient mask is the same picture and
/// costs one modifier.
extension View {
    @ViewBuilder func reflected(_ enabled: Bool, size: Double) -> some View {
        if enabled {
            VStack(spacing: 0) {
                self
                self
                    .scaleEffect(x: 1, y: -1, anchor: .bottom)
                    .mask(LinearGradient(colors: [.white.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom))
                    .frame(height: max(2, size * 0.4))
            }
        } else {
            self
        }
    }
}

/// Pins the window preview to the icon's resting slot, behind the magnified artwork.
private struct DockStablePreview: View {
    let entry: DockEntry
    let coordinator: HubCoordinator
    @ObservedObject var model: DockModel
    @State private var hoverTask: Task<Void, Never>?
    private var app: InstalledApp { entry.app }
    private var presented: Binding<Bool> {
        Binding(get: { model.previewAppID == app.id }, set: { if !$0 && model.previewAppID == app.id { model.dismissPopovers() } })
    }
    private var edge: NSRectEdge {
        model.vertical ? (coordinator.state.preferences.dockEdge == "left" ? .maxX : .minX) : .maxY
    }
    var body: some View {
        DockPreviewPopover(isPresented: presented, edge: edge) {
            DockWindowPreview(app: app, coordinator: coordinator, state: coordinator.state) { model.previewAppID = nil }
                .onHover { hovering in
                    guard model.previewAppID == app.id else { return }
                    model.previewHover.preview(app.id, inside: hovering)
                    hoverTask?.cancel()
                    if !hovering { scheduleDismiss() }
                }
        }
        .frame(width: model.iconSize, height: model.tileHeight)
        .allowsHitTesting(false)
        .onDisappear { hoverTask?.cancel() }
    }
    private func scheduleDismiss() {
        hoverTask?.cancel()
        hoverTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            if model.previewHover.mayDismiss(app.id) && model.previewAppID == app.id { model.previewAppID = nil }
        }
    }
}

private struct DockAppIcon: View {
    let entry: DockEntry
    let coordinator: HubCoordinator
    @ObservedObject var model: DockModel
    @ObservedObject private var launches: AppLaunchMonitor
    init(entry: DockEntry, coordinator: HubCoordinator, model: DockModel) {
        self.entry = entry; self.coordinator = coordinator
        self._model = ObservedObject(wrappedValue: model)
        self._launches = ObservedObject(wrappedValue: coordinator.launches)
    }
    @State private var hoverTask: Task<Void, Never>?
    @State private var dropTargeted = false
    @State private var dropAfter = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var app: InstalledApp { entry.app }
    private var launchStyle: LaunchFeedbackStyle {
        LaunchFeedbackStyle.effective(coordinator.state.preferences.dockLaunchFeedback, reduceMotion: reduceMotion)
    }
    var body: some View {
        // A native overlay owns clicks and dragging; the artwork stays centered.
            AsyncFileImage(url: app.url).frame(width: model.iconSize, height: model.iconSize)
                // Bounce only the artwork: the drag handle below still owns the hit target.
                .modifier(DockLaunchMotion(phase: launches.statuses[app.id]?.phase, style: launchStyle))
                .overlay(alignment: .topTrailing) {
                    if let badge = model.applicationBadges[app.id] {
                        Text(badge).font(.system(size: 10, weight: .bold)).monospacedDigit()
                            .foregroundStyle(.white).padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
                            .background(.red, in: Capsule()).offset(x: 4, y: -4)
                            .accessibilityLabel(model.english ? "Notification: " + badge : "消息提示：" + badge)
                    }
                }
                .reflected(model.reflections, size: model.iconSize)
            .frame(width: model.iconSize, height: model.tileHeight)
            .overlay(alignment: .bottom) { indicator.offset(y: 2).allowsHitTesting(false) }
            .contentShape(Rectangle())
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(dropTargeted ? Color.accentColor : .clear, lineWidth: 2))
            .overlay(alignment: model.vertical ? (dropAfter ? .bottom : .top) : (dropAfter ? .trailing : .leading)) {
                if dropTargeted { Color.accentColor.frame(width: model.vertical ? model.iconSize : 2, height: model.vertical ? 2 : model.iconSize).allowsHitTesting(false) }
            }
            .overlay(DockDragHandle(app: app, iconSize: model.iconSize, vertical: model.vertical, router: coordinator.dock, statusText: launches.statuses[app.id]?.message(english: model.english), locked: model.locked, activate: activate, hover: hovered,
                dragging: { active in
                    if active {
                        coordinator.state.registerApp(app)
                        hoverTask?.cancel(); model.dismissPopovers(); model.draggingID = app.id
                    }
                    else if model.draggingID == app.id { model.draggingID = nil }
                }, targeted: { active, after in
                    if active { model.previewDrag(target: app.id, after: after) }
                    if dropTargeted != active { dropTargeted = active }
                    if dropAfter != after { dropAfter = after }
                }, accept: { providers, after in
                    DockDrop.accept(providers, coordinator: coordinator, before: app.id, openWith: app, after: after)
                }, move: { id, after in
                    return coordinator.state.placeDockPayload(id, before: DockLayout.appItemID(for: app.id), after: after)
                }))
            .overlay(alignment: .bottomTrailing) {
                if let status = launches.statuses[app.id] {
                    DockLaunchFeedback(status: status, english: model.english, style: launchStyle)
                }
            }
            .onDisappear { hoverTask?.cancel(); model.previewHover.leave(app.id) }
            .contextMenu {
                if let status = launches.statuses[app.id] {
                    Text(status.message(english: model.english))
                    if status.phase == .failed || status.phase == .unconfirmed {
                        Button(model.english ? "Retry startup" : "重试启动") { launches.clear(app.id); coordinator.openApp(app) }
                        Button(model.english ? "Dismiss startup status" : "清除启动提示") { launches.clear(app.id) }
                    }
                    Divider()
                }
                Button(model.english ? "Show windows" : "显示窗口") { model.previewAppID = app.id }
                Button(model.english ? "Open" : "打开") { coordinator.openApp(app) }
                Button(coordinator.state.preferences.pinnedApps.contains(app.id) ? (model.english ? "Unpin" : "取消固定") : (model.english ? "Pin" : "固定")) {
                    coordinator.state.update { $0.dockItemOrder = model.slots.compactMap { slot in
                        switch slot.kind { case .app, .stack, .spacer: return slot.id; default: return nil }
                    } }
                    coordinator.state.pin(app)
                }
                Menu(model.english ? "Move before…" : "移到…前面") {
                    ForEach(model.entries.filter { $0.id != app.id }) { destination in
                        Button(destination.app.name) { coordinator.dock.moveItem(app.id, before: DockLayout.appItemID(for: destination.id)) }
                    }
                }.disabled(model.locked)
                Button(model.english ? "Show in Finder" : "在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([app.url]) }
                if entry.running {
                    Button(model.english ? "Hide" : "隐藏") { NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first?.hide() }
                    Divider()
                    Button(model.english ? "Quit app" : "退出应用") { NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first?.terminate() }
                    Button(model.english ? "Force quit" : "强制退出") { NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first?.forceTerminate() }
                }
            }
    }

    /// Dot or dash, matching PrimoDock's `IndicatorStyle`.
    @ViewBuilder private var indicator: some View {
        if entry.running {
            if model.indicator == "dash" {
                Capsule().fill(Color.primary.opacity(entry.active ? 0.95 : 0.5))
                    .frame(width: entry.active ? 14 : 8, height: 3)
            } else {
                Circle().fill(Color.primary.opacity(entry.active ? 0.95 : 0.5))
                    .frame(width: entry.active ? 5 : 3, height: entry.active ? 5 : 3)
            }
        } else {
            Color.clear.frame(width: 4, height: 3)
        }
    }

    private func activate() {
        // A cold window cache must never delay an ordinary application click.
        // Unknown windows fall back to native activation; hover refreshes AX data.
        performActivation()
    }
    private func performActivation() {
        hoverTask?.cancel()
        model.dismissPopovers()
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first
        let windows = coordinator.windows.filtered(app: app.id, respectVisibilityFilters: false)
        let decision = DockClickDecision.decide(mode: coordinator.state.preferences.dockClickAction,
            running: running != nil, active: running?.isActive == true && !(windows.count == 1 && windows[0].minimized),
            windowCount: windows.count, accessibility: Permissions.accessibility)
        coordinator.dock.noteClickDecision(decision)
        PerfLog.mark("dock.click", "app=\(app.id) decision=\(decision) running=\(running != nil) windows=\(windows.count)")
        switch decision {
        case .open: coordinator.openApp(app)
        case .hide: running?.hide()
        case .showAll:
            if let running { coordinator.windows.showAllWindows(of: running) }
            else { coordinator.openApp(app) }
        case .focus: if let window = windows.first { coordinator.windows.focus(window) }
        case .minimize: if let window = windows.first { coordinator.windows.minimize(window) }
        }
    }
    private func hovered(_ hovering: Bool) {
        hoverTask?.cancel()
        if !hovering {
            model.previewHover.leave(app.id)
            scheduleDismiss()
            return
        }
        let switching = model.previewAppID != nil && model.previewAppID != app.id
        // Clear stale content immediately, even if the next icon is not running.
        if switching { model.previewAppID = nil }
        let ticket = model.previewHover.enter(app.id)
        let preferences = coordinator.state.preferences
        guard preferences.dockPreviewOnHover, entry.running, NSEvent.pressedMouseButtons == 0 else { return }
        let delay = switching ? 0 : max(0, min(2, preferences.dockPreviewDelay))
        let minWindows = max(1, preferences.dockPreviewMinWindows)
        hoverTask = Task { @MainActor in
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard coordinator.dock.pointerIsOverApp(app.id), model.previewHover.accepts(ticket, id: app.id), model.stackID == nil,
                  model.draggingID == nil, NSEvent.pressedMouseButtons == 0 else { return }
            let cached = coordinator.windows.filtered(app: app.id, respectVisibilityFilters: false)
            // Present the shell before AX enumeration/capture. The popover loads
            // windows asynchronously; a cold cache must not delay its appearance.
            if minWindows == 1 || !Permissions.accessibility || cached.count >= minWindows {
                model.previewAppID = app.id
                return
            }
            await coordinator.windows.refresh(app: app.id)
            guard !Task.isCancelled, coordinator.dock.pointerIsOverApp(app.id), model.previewHover.accepts(ticket, id: app.id),
                  model.stackID == nil, model.draggingID == nil, NSEvent.pressedMouseButtons == 0 else { return }
            if coordinator.windows.filtered(app: app.id, respectVisibilityFilters: false).count >= minWindows {
                model.previewAppID = app.id
            }
        }
    }
    private func scheduleDismiss() {
        hoverTask?.cancel()
        hoverTask = Task { @MainActor in
            // Enough time to cross the arrow into the preview, without leaving
            // an old application floating over unrelated icons for 280ms.
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            if model.previewHover.mayDismiss(app.id) && model.previewAppID == app.id { model.previewAppID = nil }
        }
    }

}

/// A folder shown as a stack, the way the system Dock does it: click for a grid
/// of what is inside, newest first.
///
/// PrimoDock's `FolderStack` offers two view styles and three sort orders
/// (`View as` grid / list, `Sort by` Name / Kind / Date Added) and a cap
/// (`List at most`). The choices are stored per folder, with a shared default.
private struct DockStackIcon: View {
    let stack: DockStack
    let coordinator: HubCoordinator
    @ObservedObject var model: DockModel
    @ObservedObject private var state: HubState
    init(stack: DockStack, coordinator: HubCoordinator, model: DockModel) {
        self.stack = stack; self.coordinator = coordinator; self.model = model; self.state = coordinator.state
    }
    @State private var fileTargeted = false
    private var badge: Int? { model.stackCounts[stack.path] }
    var body: some View {
        Button { openStack() } label: {
            AsyncFileImage(url: stack.url).frame(width: model.iconSize, height: model.iconSize)
                    .overlay(alignment: .topTrailing) {
                        // `DownloadsWatcher.newCount`: what landed since the stack was
                        // last opened. The count clears when it is opened.
                        if let badge {
                            Text(badge > 99 ? "99+" : String(badge))
                                .font(.system(size: 9, weight: .semibold)).monospacedDigit()
                                .padding(3).background(.regularMaterial, in: Circle())
                        }
                    }
                    .reflected(model.reflections, size: model.iconSize)
                .frame(width: model.iconSize, height: model.tileHeight)
        }.buttonStyle(.plain).help(stack.name)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(fileTargeted ? Color.accentColor : .clear, lineWidth: 2))
            .overlay(
                DockItemHandle(itemID: "stack:" + stack.path, iconSize: model.iconSize, vertical: model.vertical,
                    router: coordinator.dock, locked: model.locked, dragSymbol: "folder", label: stack.name,
                    activate: { openStack() },
                    dragging: { active in model.draggingID = active ? "stack:" + stack.path : nil },
                    targeted: { active, after in if active { model.previewDrag(target: "stack:" + stack.path, after: after) } },
                    accept: { providers, after in
                        DockDrop.accept(providers, coordinator: coordinator, before: "stack:" + stack.path, openWith: nil, after: after)
                    },
                    move: { id, after in
                        coordinator.state.placeDockPayload(id, before: "stack:" + stack.path, after: after)
                    })
            )
            .onDrop(of: [.fileURL], isTargeted: $fileTargeted) { providers in
                FileDrop.urls(from: providers) { urls in coordinator.move(urls, into: stack) }
            }
            .contextMenu {
                Button(model.english ? "Open in Finder" : "在访达中打开") { NSWorkspace.shared.open(stack.url) }
                Button(model.english ? "Remove stack" : "移除堆栈") { coordinator.state.update { $0.dockStacks = DockStackReader.toggling(stack.path, in: $0.dockStacks) } }
            }
    }

    private func openStack() {
        model.previewAppID = nil; model.stackID = stack.id
        // Opening is what clears the badge.
        model.markStackOpened(stack.path, state: coordinator.state)
    }

}

/// Keep the popover outside LensTile so magnification cannot move the open folder.
private struct DockStackAnchor: View {
    let stack: DockStack
    let coordinator: HubCoordinator
    @ObservedObject var model: DockModel
    private var presented: Binding<Bool> {
        Binding(get: { model.stackID == stack.id }, set: {
            if !$0 && model.stackID == stack.id { model.stackID = nil }
        })
    }

    var body: some View {
        Color.clear.frame(width: model.iconSize, height: model.tileHeight)
            .allowsHitTesting(false)
            .popover(isPresented: presented, arrowEdge: model.vertical ? (coordinator.state.preferences.dockEdge == "left" ? .leading : .trailing) : .bottom) {
                DockStackPanel(stack: stack, coordinator: coordinator, model: model, state: coordinator.state)
            }
    }
}

private struct DockStackPanel: View {
    let stack: DockStack
    let coordinator: HubCoordinator
    @ObservedObject var model: DockModel
    @ObservedObject var state: HubState
    @State private var items: [DockStackItem] = []
    @State private var loading = true
    @State private var query = ""
    private var options: DockStackOptions { state.preferences.stackOptions(for: stack.path) }
    private func update(_ body: @escaping (inout DockStackOptions) -> Void) {
        var value = options
        body(&value)
        coordinator.state.update { $0.setStackOptions(value, for: stack.path) }
    }

    private var shown: [DockStackItem] {
        DockStackReader.matching(items, query: query) { item in
            let localized = FileManager.default.displayName(atPath: item.path)
            return localized.hasSuffix(".app") ? String(localized.dropLast(4)) : localized
        }
    }

    private var gridColumnCount: Int {
        if items.count <= 8 { return max(4, min(items.count, 5)) }
        if items.count <= 20 { return 6 }
        return 8
    }

    private var gridPanelWidth: CGFloat {
        let cols = CGFloat(gridColumnCount)
        let ideal = cols * 94 + (cols - 1) * 8 + 36
        let screenMax = (NSScreen.main?.visibleFrame.width ?? 1280) - 80
        return min(ideal, min(860, max(420, screenMax)))
    }

    var body: some View {
        let isGrid = options.viewStyle == .grid
        let panelWidth: CGFloat = isGrid ? gridPanelWidth : 460
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                // One row, so the title, count and controls share width instead of stacking
                // on top of each other. A centered title over the search field is what
                // collided in both the grid and the narrower list.
                HStack(spacing: 8) {
                    Button {
                        model.stackID = nil
                        NSWorkspace.shared.open(stack.url)
                    } label: {
                        Label(model.english ? "Finder" : "在访达中打开", systemImage: "folder")
                            .font(.system(size: 11.5, weight: .medium))
                            .labelStyle(.titleAndIcon)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(model.english ? "Open in Finder" : "在访达中打开")

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        Text(stack.name)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if !loading {
                            Text(query.isEmpty ? "\(items.count)" : "\(shown.count)")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                                .fixedSize()
                        }
                    }
                    .frame(minWidth: 0)
                    .layoutPriority(-1)

                    Spacer(minLength: 8)

                    HStack(spacing: 2) {
                        viewStyleButton(.grid, symbol: "square.grid.2x2", help: model.english ? "Grid" : "网格")
                        viewStyleButton(.list, symbol: "list.bullet", help: model.english ? "List" : "列表")
                    }
                    .padding(2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .fixedSize()

                    Menu {
                        Section(model.english ? "Sort By" : "排序方式") {
                            sortButton(.name, title: model.english ? "Name" : "名称")
                            sortButton(.kind, title: model.english ? "Kind" : "类型")
                            sortButton(.dateAdded, title: model.english ? "Date Added" : "添加日期")
                        }
                        Divider()
                        Section(model.english ? "Display Limit" : "显示数量") {
                            Button {
                                update { $0.showAll = true }
                            } label: {
                                if options.showAll { Label(model.english ? "Show All" : "显示全部", systemImage: "checkmark") }
                                else { Text(model.english ? "Show All" : "显示全部") }
                            }
                            ForEach([24, 48, 96, 200], id: \.self) { cap in
                                Button {
                                    update { $0.showAll = false; $0.limit = cap }
                                } label: {
                                    let title = model.english ? "Up to \(cap) items" : "最多 \(cap) 项"
                                    if !options.showAll && options.limit == cap { Label(title, systemImage: "checkmark") }
                                    else { Text(title) }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down.circle")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.primary.opacity(0.06), in: Circle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(model.english ? "Sort & display options" : "排序与显示数量")
                }
                folderSearch
            }
            .padding(.horizontal, 4)

            if loading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .frame(height: 120)
            } else if items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(model.english ? "This folder is empty." : "这个文件夹是空的。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 110)
            } else {
                // Height follows the unfiltered folder. Typing only changes which cells
                // are inside that same scroll view.
                ZStack {
                    if isGrid { gridBody } else { listBody }
                    if shown.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(.secondary)
                            Text(model.english ? "No matches." : "没有匹配的项目。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: panelWidth)
        .task(id: reloadKey) {
            let stack = stack, options = options
            let result = await Task.detached(priority: .utility) { DockStackReader.items(of: stack, options: options) }.value
            guard !Task.isCancelled else { return }
            items = result; loading = false
        }
    }

    private var folderSearch: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            FolderQueryField(text: $query, placeholder: model.english ? "Search" : "搜索")
                .frame(height: 16)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(model.english ? "Clear" : "清除")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 26)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .accessibilityLabel(model.english ? "Search this folder" : "搜索此文件夹")
    }

    private func viewStyleButton(_ style: DockStackOptions.ViewStyle, symbol: String, help: String) -> some View {
        let active = options.viewStyle == style
        return Button { update { $0.viewStyle = style } } label: {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(active ? .primary : .secondary)
                .frame(width: 26, height: 22)
                .background(active ? Color.primary.opacity(0.12) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func sortButton(_ order: DockStackOptions.SortOrder, title: String) -> some View {
        Button { update { $0.sortOrder = order } } label: {
            if options.sortOrder == order { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    /// Reloads when the folder or any of its options change.
    private var reloadKey: String { "\(stack.path)|\(options.viewStyle.rawValue)|\(options.sortOrder.rawValue)|\(options.showAll)|\(options.limit)" }

    private var gridBody: some View {
        let cols = gridColumnCount
        let rows = max(1, (items.count + cols - 1) / cols)
        let rowHeight: CGFloat = 104
        let maxHeight = min(540, max(240, (NSScreen.main?.visibleFrame.height ?? 900) * 0.62))
        let contentHeight = min(maxHeight, CGFloat(rows) * rowHeight + CGFloat(max(0, rows - 1)) * 6 + 8)
        return ScrollView(.vertical) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: cols), spacing: 6) {
                ForEach(shown) { item in
                    DockStackGridCell(item: item) {
                        model.stackID = nil
                        NSWorkspace.shared.open(item.url)
                    }
                }
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 4)
        }
        .frame(height: contentHeight)
        .clipped()
    }

    private var listBody: some View {
        let maxHeight = min(480, max(240, (NSScreen.main?.visibleFrame.height ?? 900) * 0.56))
        return ScrollView(.vertical) {
            LazyVStack(spacing: 2) {
                ForEach(shown) { item in
                    DockStackListRow(item: item) {
                        model.stackID = nil
                        NSWorkspace.shared.open(item.url)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .frame(height: min(maxHeight, CGFloat(max(items.count, 1)) * 34 + 4))
        .clipped()
    }
}

/// AppKit field so a folder popover on the nonactivating bar can take the keyboard.
private struct FolderQueryField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeNSView(context: Context) -> FolderSearchTextField {
        let field = FolderSearchTextField()
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.textColor = .labelColor
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.maximumNumberOfLines = 1
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel(placeholder)
        return field
    }
    func updateNSView(_ field: FolderSearchTextField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
            field.setAccessibilityLabel(placeholder)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if text.wrappedValue != field.stringValue { text.wrappedValue = field.stringValue }
        }
    }
}

private final class FolderSearchTextField: NSTextField {
    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if let window {
            if window.canBecomeKey {
                window.makeKey()
            } else if let bar = window.parent as? DockBarPanel {
                bar.allowsKey = true
                window.makeKey()
                if !window.isKeyWindow { bar.makeKey() }
            }
        }
        super.mouseDown(with: event)
    }
}

private struct DockStackGridCell: View {
    let item: DockStackItem
    let open: () -> Void
    @State private var hovered = false

    private var displayName: String {
        let localized = FileManager.default.displayName(atPath: item.path)
        return localized.hasSuffix(".app") ? String(localized.dropLast(4)) : localized
    }

    var body: some View {
        Button(action: open) {
            VStack(spacing: 5) {
                AsyncFileImage(url: item.url)
                    .frame(width: 60, height: 60)
                    .shadow(color: .black.opacity(hovered ? 0.22 : 0.10), radius: hovered ? 5 : 2, y: 2)
                Text(displayName)
                    .font(.system(size: 11.5, weight: hovered ? .medium : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .truncationMode(.tail)
                    .frame(height: 28, alignment: .top)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.09) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(item.name)
    }
}

private struct DockStackListRow: View {
    let item: DockStackItem
    let open: () -> Void
    @State private var hovered = false

    private var displayName: String {
        let localized = FileManager.default.displayName(atPath: item.path)
        return localized.hasSuffix(".app") ? String(localized.dropLast(4)) : localized
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                AsyncFileImage(url: item.url, smallIcon: true).frame(width: 22, height: 22)
                Text(displayName)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 12)
                Text(item.kind)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(item.dateAdded, format: .dateTime.year().month().day())
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(item.name)
    }
}

/// Minimized windows stay in the bar, so a window you minimize never becomes
/// something you have to hunt for. The system Dock only offers this as an option
/// and mixes the windows in with the app icons.
private struct DockMinimizedIcon: View {
    let window: HubWindow
    let coordinator: HubCoordinator
    @ObservedObject var model: DockModel
    var body: some View {
        Button { coordinator.windows.focus(window) } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.10))
                AsyncFileImage(url: window.appURL).frame(width: model.iconSize * 0.52, height: model.iconSize * 0.52)
            }
            .frame(width: model.iconSize, height: model.iconSize)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "minus")
                    .font(.system(size: max(7, model.iconSize * 0.17), weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: model.iconSize * 0.30, height: model.iconSize * 0.30)
                    .background(.regularMaterial, in: .rect(cornerRadius: model.iconSize * 0.08))
                    .padding(1)
            }
            .frame(width: model.iconSize, height: model.tileHeight)
        }
        .buttonStyle(.plain)
        .help(window.title.isEmpty ? window.appName : window.title)
        .contextMenu {
            Button(model.english ? "Restore" : "还原并聚焦") { coordinator.windows.focus(window) }
            Button(model.english ? "Close window" : "关闭窗口") { coordinator.closeFromMenu(window) }
        }
    }
}

/// The system Trash artwork, with file drops and explicit emptying confirmation.
private struct DockTrashIcon: View {
    let coordinator: HubCoordinator
    @ObservedObject var model: DockModel
    @State private var targeted = false
    @State private var confirmingEmpty = false
    var body: some View {
        Button { NSWorkspace.shared.open(TrashFolders.userTrash()) } label: {
            Image(nsImage: DockTrashArtwork.image(for: model.trashState))
                    .renderingMode(.original).resizable().interpolation(.high).scaledToFit()
                    .frame(width: model.iconSize, height: model.iconSize)
                    .reflected(model.reflections, size: model.iconSize)
                .frame(width: model.iconSize, height: model.tileHeight)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(targeted ? Color.accentColor : .clear, lineWidth: 2))
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            FileDrop.urls(from: providers) { urls in coordinator.moveToTrash(urls) }
        }
        .contextMenu {
            Button(model.english ? "Open Trash" : "打开废纸篓") { NSWorkspace.shared.open(TrashFolders.userTrash()) }
            Divider()
            Button(model.english ? "Empty Trash" : "清倒废纸篓") { confirmingEmpty = true }
                .disabled(model.trashState != .full)
        }
        .confirmationDialog(
            model.english ? "Permanently erase the items in the Trash?" : "要永久删除废纸篓里的项目吗？",
            isPresented: $confirmingEmpty, titleVisibility: .visible
        ) {
            Button(model.english ? "Empty Trash" : "清倒废纸篓", role: .destructive) { coordinator.emptyTrash() }
            Button(model.english ? "Cancel" : "取消", role: .cancel) {}
        }
    }

    private var helpText: String {
        switch model.trashState {
        case .full: return model.english ? "Trash — drop files here" : "废纸篓 — 把文件拖到这里"
        case .empty: return model.english ? "Trash is empty" : "废纸篓是空的"
        case .unreadable:
            // Never claim it is empty when we were not allowed to look.
            return model.english
                ? "Trash — grant Full Disk Access to see whether it holds anything"
                : "废纸篓 — 授予完全磁盘访问权限后才能知道里面有没有东西"
        }
    }
}

private struct DockWindowPreview: View {
    let app: InstalledApp
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    var dismiss: () -> Void
    @State private var loading = true
    var body: some View {
        let windows = coordinator.windows.filtered(app: app.id, respectVisibilityFilters: false)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                AsyncFileImage(url: app.url).frame(width: 22, height: 22)
                Text(app.name).font(.headline); Spacer()
                if loading { ProgressView().controlSize(.small) }
                else { Text(state.text("\(windows.count) 个窗口", "\(windows.count) windows")).font(.caption).foregroundStyle(.secondary) }
            }
            if !Permissions.accessibility {
                Text(state.text("需要辅助功能权限才能读取窗口。", "Accessibility access is needed to read windows.")).font(.callout)
                Button(state.text("打开权限中心", "Open permissions")) { dismiss(); coordinator.showPermissions() }
            } else if !loading && windows.isEmpty {
                Text(state.text("此应用没有可用窗口。", "This app has no available windows.")).font(.callout).foregroundStyle(.secondary)
            } else if !windows.isEmpty {
                GeometryReader { viewport in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(windows) { window in
                                WindowCard(window: window, coordinator: coordinator, state: state, quickActions: true) {
                                    dismiss()
                                    coordinator.windows.focus(window)
                                }.frame(width: 210)
                            }
                        }.frame(minWidth: viewport.size.width, alignment: .center)
                    }
                }.frame(height: state.preferences.previews ? 206 : 100)
            }
            if !state.preferences.previews {
                Button(state.text("开启窗口缩略图", "Enable window thumbnails")) { state.update { $0.previews = true } }.font(.caption)
            } else if !Permissions.screen {
                Text(state.text("屏幕录制未授权：仍可查看标题和切换窗口。", "Screen Recording access is missing; titles and switching remain available.")).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(14).frame(width: min(700, max(260, Double(windows.count) * 218 + 28)))
            .task(id: app.id) {
                let perfStart = PerfLog.begin("preview.task")
                await coordinator.windows.refresh(app: app.id); loading = false
                if PerfLog.enabled {
                    PerfLog.since(perfStart, "preview.ready", "app=\(app.id) windows=\(coordinator.windows.filtered(app: app.id, respectVisibilityFilters: false).count)")
                }
                // One follow-up pass catches a window that was still being created as the
                // pointer arrived. No repeating timer: an open card must not keep polling
                // another process, and it must not republish the window list either.
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                await coordinator.windows.refresh(app: app.id)
            }
    }
}
