import SwiftUI
import AppKit
import Combine
import HubCore

/// One presentation owns its selection, its source list and its identity.
///
/// `session` is the identity every asynchronous piece of work carries: the inventory
/// refresh, each thumbnail capture and each hover delay. Closing the panel and opening
/// it again produces a new session, so a late result from the previous presentation can
/// neither update the new list nor clear its loading state. `isPresented` alone could not
/// express that — it is true again by the time the old work returns.
/// Where the switcher sits. Rounded so a later open on the same display compares
/// equal and does not call `setFrame`.
enum SwitcherPanelFrame {
    static func centered(in visible: CGRect) -> NSRect {
        let width = min(1160, max(360, visible.width - 64)).rounded()
        let height = min(680, max(280, visible.height - 64)).rounded()
        return NSRect(x: (visible.midX - width / 2).rounded(),
                      y: (visible.midY - height / 2).rounded(),
                      width: width, height: height)
    }
    static func alreadyPlaced(_ current: NSRect, _ target: NSRect) -> Bool {
        abs(current.origin.x - target.origin.x) < 0.5
            && abs(current.origin.y - target.origin.y) < 0.5
            && abs(current.size.width - target.size.width) < 0.5
            && abs(current.size.height - target.size.height) < 0.5
    }
}

@MainActor
final class SwitcherModel: ObservableObject {
    @Published private(set) var items: [HubWindow] = []
    @Published private(set) var source: [HubWindow] = []
    /// Prepare resets the field for a new session. That must not count as typing,
    /// or the release-to-confirm modifiers just stored are thrown away.
    private var preparing = false
    @Published var query = "" { didSet { if query != oldValue { if !preparing { pinInput("query") }; rebuild(preservingSelection: false) } } }
    @Published var appFilter: String? { didSet { if appFilter != oldValue { if !preparing { pinInput("app-filter") }; rebuild(preservingSelection: false) } } }
    @Published var index = 0
    @Published var isPresented = false
    @Published private(set) var session: UInt64 = 0
    @Published var loading = false
    @Published var focusRevision = 0
    @Published var columns = 4
    /// Set as soon as the person types, focuses the search field or starts an IME
    /// composition. From then on releasing the hotkey must not activate anything: the
    /// session belongs to the text field and Return is the confirmation.
    @Published private(set) var inputPinned = false
    /// Screen rectangles of the cards in the current presentation. Used to place the
    /// hover preview beside the card and to aim acceptance input at a real card.
    private(set) var cardFrames: [String: CGRect] = [:]
    /// Cards that have been confirmed closed and are playing their exit. Kept separate
    /// from `items` so the grid reflows *after* the card is gone, not underneath it.
    @Published private(set) var closing: Set<String> = []
    /// Cards whose dissolve overlay is actually on screen. Only those leave in one frame;
    /// a fragments close that could not draw the field uses the ordinary fade.
    private var dissolving: Set<String> = []
    /// How many times the visible list has been recomputed. Acceptance and tests read it to
    /// prove that an update with an identical list does not rebuild every card.
    private(set) var rebuilds = 0
    /// Identities removed during this presentation. A refresh that still returns the
    /// window for a moment cannot make the card reappear.
    private var removed: Set<String> = []
    /// Short, in-panel feedback for a close that did not happen.
    @Published private(set) var closeHint: String?
    private var closeHintTask: Task<Void, Never>?
    var endInput: (() -> Void)?
    var releaseModifiers: NSEvent.ModifierFlags = []
    private var openingPID: pid_t?
    private var openingWindowID: String?
    private var hasNavigated = false
    /// Arrow keys may scroll the grid. Opening must not: the panel is already
    /// visible, and a scroll on that first frame reads as the window jumping.
    var animatesSelection = false
    var selected: HubWindow? { items.indices.contains(index) ? items[index] : nil }
    var applications: [HubWindow] {
        var seen = Set<String>()
        return source.filter { seen.insert($0.bundleID).inserted }
    }
    func count(for bundle: String) -> Int { (source.filter { $0.bundleID == bundle }).count }
    /// The line under a card. A window title that is some other app's name would point at
    /// the wrong application, so the card keeps the name of the app that owns the window.
    func cardCaption(for window: HubWindow) -> String {
        let listed = applications.map(\.appName)
        let running = NSWorkspace.shared.runningApplications.compactMap(\.localizedName)
        let others = Array(Set(listed + running).filter {
            $0.compare(window.appName, options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame
        })
        return SwitcherCardLabel.text(appName: window.appName, title: window.title, otherAppNames: others)
    }
    func prepare(_ windows: [HubWindow], frontPID: pid_t? = nil, frontWindowID: String? = nil, app: String? = nil,
                 release: NSEvent.ModifierFlags = [], preserveCaptures: Bool = false) {
        // A warm reopen keeps the session. Bumping it restarts every card's thumbnail
        // task, and the panel then draws placeholders and snaps to the new images.
        if !preserveCaptures {
            session &+= 1
            cardFrames.removeAll()
        }
        openingPID = frontPID; openingWindowID = frontWindowID; hasNavigated = false
        inputPinned = false; releaseModifiers = release
        closing = []; removed = []; dissolving = []; closeHint = nil
        closeHintTask?.cancel(); closeHintTask = nil
        animatesSelection = false
        preparing = true
        let queryChanged = !query.isEmpty
        let filterChanged = appFilter != app
        if source.map(\.signature) != windows.map(\.signature) { source = windows }
        if queryChanged { query = "" }
        if filterChanged { appFilter = app }
        if !queryChanged && !filterChanged { rebuild(preservingSelection: false) }
        preparing = false
        selectInitial()
    }
    /// True while this piece of asynchronous work still belongs to the visible panel.
    func isCurrent(_ value: UInt64) -> Bool { isPresented && value == session }
    func update(_ windows: [HubWindow]) {
        // A confirmed close removes the window from the shared list immediately, but the
        // card still has one short beat to fade. Holding it at its old index until the
        // exit finishes is what turns "card vanishes, grid jumps" into "card leaves, the
        // neighbours move into the gap".
        var next = windows
        for (offset, window) in source.enumerated()
        where closing.contains(window.id) && !next.contains(where: { $0.id == window.id }) {
            next.insert(window, at: min(offset, next.count))
        }
        // The window service publishes only when the signature changes, but a close, a
        // focus change and a preview refresh can still deliver the same list twice in a
        // row. Rebuilding then re-diffs every card for no visible difference, which is
        // exactly the hitch that shows up while arrowing through the grid.
        if next.map(\.signature) == source.map(\.signature) {
            if PerfLog.enabled { PerfLog.mark("switcher.update.skipped", "items=\(items.count)") }
            return
        }
        source = next
        rebuild(preservingSelection: true)
        if !hasNavigated && query.isEmpty { selectInitial() }
    }
    func move(_ step: Int) {
        guard !items.isEmpty else { return }
        hasNavigated = true
        animatesSelection = true
        let next = ((index + step) % items.count + items.count) % items.count
        if index != next { index = next }
    }
    func moveRow(_ step: Int) {
        guard !items.isEmpty else { return }
        let columns = max(1, self.columns)
        let rows = (items.count + columns - 1) / columns
        let row = ((index / columns + step) % rows + rows) % rows
        select(min(items.count - 1, row * columns + index % columns))
    }
    func select(_ value: Int) {
        hasNavigated = true
        animatesSelection = true
        let next = max(0, min(items.count - 1, value))
        if index != next { index = next }
    }
    func select(id: String) { if let value = items.firstIndex(where: { $0.id == id }) { select(value) } }
    func focusSearch() { pinInput("focus-search"); focusRevision += 1 }
    func noteCardFrame(_ rect: CGRect, id: String) { cardFrames[id] = rect }

    // MARK: - Closing

    /// How a confirmed card leaves the grid.
    enum ExitStyle {
        /// Fade in place for one beat, then reflow. Used when fragments are unavailable.
        case fade
        /// Leave immediately and let the neighbours reflow. The dissolve overlay (or no
        /// animation at all) covers the moment the card was there.
        case instant
        /// Leave without any animation.
        case none
    }

    /// Hides the card on the key press. The grid slot stays until the close is confirmed,
    /// so a refusal puts the same card back instead of jumping the neighbours and then
    /// undoing it. Assigning the set (not mutating it) is what publishes the opacity.
    func beginDeparture(_ id: String, dissolving dust: Bool = false) {
        guard !removed.contains(id) else { return }
        if dust { dissolving.insert(id) } else { dissolving.remove(id) }
        var next = closing
        next.insert(id)
        closing = next
    }
    /// Fade mode hid the card on the key press. Hold the slot until that fade has been
    /// on screen for its full beat, then reflow. A close that already took longer than
    /// the fade reflows immediately.
    func finishFade(_ id: String, started: CFAbsoluteTime) {
        guard closing.contains(id), !removed.contains(id) else { return }
        let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1000
        let remain = max(0, Double(Exit.fade) - elapsed)
        Task { @MainActor in
            if remain > 0 { try? await Task.sleep(for: .milliseconds(remain)) }
            guard self.closing.contains(id), !self.removed.contains(id) else { return }
            self.commitDeparture(id)
        }
    }
    /// The window is gone: drop the slot and let the neighbours reflow under the dissolve.
    func commitDeparture(_ id: String) {
        guard !removed.contains(id) else { return }
        dissolving.remove(id)
        var next = closing
        next.remove(id)
        closing = next
        removed.insert(id)
        PerfLog.mark("switcher.close.removed", "id=\(id) style=commit")
        withAnimation(.easeOut(duration: Exit.reflow)) { rebuild(preservingSelection: true) }
    }
    /// The close did not happen. The card fades back in; the slot never moved.
    func cancelDeparture(_ id: String) {
        guard closing.contains(id) else { return }
        dissolving.remove(id)
        var next = closing
        next.remove(id)
        closing = next
    }
    func closeInFlight(_ id: String) -> Bool { closing.contains(id) || removed.contains(id) }

    /// Plays the exit for a window the system has already confirmed gone.
    ///
    /// Used when there is no live departure (reduce motion, or the "none" setting).
    /// Removing the item first would make the card vanish instantly, which is what the
    /// old build did for every close.
    func playExit(_ id: String, style: ExitStyle) {
        guard !removed.contains(id), !closing.contains(id) else { return }
        switch style {
        case .instant:
            closing.remove(id)
            removed.insert(id)
            PerfLog.mark("switcher.close.removed", "id=\(id) style=instant")
            withAnimation(.easeOut(duration: Exit.reflow)) { rebuild(preservingSelection: true) }
            return
        case .none:
            removed.insert(id)
            rebuild(preservingSelection: true)
            return
        case .fade:
            break
        }
        closing.insert(id)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Exit.fade))
            guard self.closing.contains(id) else { return }
            self.closing.remove(id)
            self.removed.insert(id)
            PerfLog.mark("switcher.close.removed", "id=\(id)")
            withAnimation(.easeOut(duration: Exit.reflow)) { self.rebuild(preservingSelection: true) }
        }
    }
    /// The close did not happen: put the card back exactly as it was.
    func cancelExit(_ id: String) { cancelDeparture(id) }
    func isClosing(_ id: String) -> Bool { closing.contains(id) }
    func isDissolving(_ id: String) -> Bool { dissolving.contains(id) }

    func showCloseHint(_ text: String) {
        closeHint = text
        closeHintTask?.cancel()
        closeHintTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self.closeHint = nil
        }
    }
    enum Exit {
        /// Long enough to read as a movement, short enough not to delay the next key.
        static let fade = 120
        static let reflow = 0.16
    }
    /// Typing, pasting or an IME composition takes the session away from the release
    /// policy. Called from the text change, from ⌘F and whenever marked text is seen.
    func pinInput(_ reason: String = "unspecified") {
        guard !inputPinned else { return }
        if PerfLog.enabled { PerfLog.mark("switcher.pin", "reason=\(reason)") }
        inputPinned = true
        releaseModifiers = []
    }
    var canCommitRelease: Bool { isPresented && !inputPinned && !releaseModifiers.isEmpty }
    func shouldCommitRelease(_ flags: NSEvent.ModifierFlags) -> Bool {
        canCommitRelease && !items.isEmpty && flags.intersection(releaseModifiers).isEmpty
    }
    /// Neighbour selection when the selected window disappears. Identity is still the
    /// key: the row that was after it is preferred, then the one before it, and only
    /// then the clamped index. An offset alone would silently land on a stranger.
    private func rebuild(preservingSelection: Bool) {
        let identity = preservingSelection ? selected?.id : nil
        let previous = items.map(\.id)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = source.filter {
            !removed.contains($0.id) &&
            (appFilter == nil || $0.bundleID == appFilter) &&
            (needle.isEmpty || ($0.appName + " " + $0.title).localizedStandardContains(needle))
        }
        let nextIndex: Int
        if let identity, let found = next.firstIndex(where: { $0.id == identity }) {
            nextIndex = found
        } else if let identity, let old = previous.firstIndex(of: identity) {
            let survivors = Set(next.map(\.id))
            let after = previous[(old + 1)...].first { survivors.contains($0) }
            let before = previous[..<old].last { survivors.contains($0) }
            if let keep = after ?? before, let found = next.firstIndex(where: { $0.id == keep }) { nextIndex = found }
            else { nextIndex = 0 }
        } else {
            nextIndex = min(index, max(0, next.count - 1))
        }
        if !preservingSelection { hasNavigated = true }
        if nextIndex == index && next.map(\.signature) == items.map(\.signature) { return }
        rebuilds += 1
        items = next
        if index != nextIndex { index = nextIndex }
    }
    private func selectInitial() {
        let current = openingWindowID.flatMap { id in items.firstIndex { $0.id == id } }
            ?? openingPID.flatMap { pid in items.firstIndex { $0.pid == pid } }
        let next = items.indices.first(where: { $0 != current }) ?? 0
        if index != next { index = next }
        // Source updates before the first key stroke should continue choosing
        // the previous window, including when the first snapshot was empty.
        hasNavigated = false
    }
    static func columnCount(width: CGFloat, size: String) -> Int {
        let minimum: CGFloat = size == "small" ? 165 : size == "large" ? 270 : 215
        return max(1, min(5, Int((max(0, width) + 12) / (minimum + 12))))
    }
}

@MainActor
private final class SwitcherInputTokens: ObservableObject {
    var local: Any?
    var global: Any?
    var mouse: Any?
    var deactivation: AnyCancellable?
    func stop() {
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
        if let mouse { NSEvent.removeMonitor(mouse) }
        local = nil; global = nil; mouse = nil; deactivation = nil
    }
}

struct WindowSwitcherView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    @ObservedObject var model: SwitcherModel
    weak var hostWindow: NSWindow?
    var dismiss: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var input = SwitcherInputTokens()
    @StateObject private var preview = SwitcherPreviewController()
    @Namespace private var selectionHalo

    private var showsAppDock: Bool {
        state.preferences.switcherGroupsApps && !model.applications.isEmpty
    }
    private var primaryInk: Color { colorScheme == .dark ? Color.white.opacity(0.92) : Color.black.opacity(0.86) }
    private var secondaryInk: Color { colorScheme == .dark ? Color.white.opacity(0.62) : Color.black.opacity(0.55) }

    var body: some View {
        let dark = colorScheme == .dark
        VStack(spacing: 10) {
            VStack(spacing: 14) {
                header
                GeometryReader { geometry in
                    let count = SwitcherModel.columnCount(width: geometry.size.width, size: state.preferences.switcherCardSize)
                    Group {
                        if model.items.isEmpty { empty }
                        else {
                            ScrollViewReader { proxy in
                                ScrollView {
                                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: count), spacing: 14) {
                                        ForEach(Array(model.items.enumerated()), id: \.element.id) { entry in
                                            switcherCell(entry.element, ordinal: entry.offset + 1,
                                                         selected: model.index == entry.offset)
                                                .id(entry.element.id)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 8)
                                }
                                .onChange(of: model.selected?.id) { _, id in
                                    guard let id else { return }
                                    if model.animatesSelection && !reduceMotion {
                                        withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) }
                                    } else {
                                        proxy.scrollTo(id)
                                    }
                                }
                            }
                        }
                    }
                    .onAppear { model.columns = count }
                    .onChange(of: count) { _, value in model.columns = value }
                }
                footer
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 14)
            .modifier(SwitcherGlassStage(reduceTransparency: reduceTransparency, dark: dark))

            if showsAppDock {
                SwitcherAppDock(state: state, model: model, reduceMotion: reduceMotion, reduceTransparency: reduceTransparency, dark: dark)
            }
        }
        .padding(18)
        .onAppear { if model.isPresented { startInput(); focusAfterPresentation() } }
        .onChange(of: model.isPresented) { _, shown in
            if shown { startInput(); focusAfterPresentation() } else { stopInput() }
        }
        .onDisappear { stopInput(); preview.hide() }
        .onChange(of: model.loading) { _, loading in
            if !loading { commitReleasedModifiersIfNeeded() }
        }
        .onChange(of: model.items.count) { _, _ in commitReleasedModifiersIfNeeded() }
        .onReceive(state.$windows) { _ in
            // @Published emits before its stored value changes.
            let session = model.session
            Task { @MainActor in
                guard model.isCurrent(session) else { return }
                model.update(coordinator.windows.filtered())
            }
        }
    }

    // MARK: Header (Adaptive Liquid Glass centered search pill + keycaps + settings gear)

    private var header: some View {
        let dark = colorScheme == .dark
        return ZStack {
            // Centered floating search capsule
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                SwitcherSearchField(model: model, placeholder: state.text("搜索应用、窗口…", "Search apps, windows…"),
                    dark: dark,
                    move: { model.move($0) }, moveRow: { model.moveRow($0) }, activate: { activate() }, dismiss: dismiss)
                    .frame(height: 22)
                // A fixed slot: inserting the spinner on every open shifted the field.
                ZStack {
                    if model.loading { ProgressView().controlSize(.mini) }
                }
                .frame(width: 14, height: 14)
                if !model.query.isEmpty {
                    Button { model.query = ""; model.focusSearch() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(state.text("清空搜索", "Clear search"))
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: 360)
            .frame(height: 34)
            .background(dark ? Color.white.opacity(0.09) : Color.black.opacity(0.055), in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    dark
                        ? Color.white.opacity(model.query.isEmpty ? 0.16 : 0.40)
                        : Color.black.opacity(model.query.isEmpty ? 0.10 : 0.24),
                    lineWidth: 0.75
                )
            )

            // Flanking left filter chip & right shortcut badges / actions
            HStack(spacing: 8) {
                if let bundle = model.appFilter, let app = model.applications.first(where: { $0.bundleID == bundle }) {
                    Button { model.appFilter = nil } label: {
                        HStack(spacing: 6) {
                            AsyncFileImage(url: app.appURL, smallIcon: true).frame(width: 16, height: 16)
                            Text(app.appName)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(dark ? Color.white.opacity(0.11) : Color.black.opacity(0.06), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                    .help(state.text("清除应用筛选", "Clear app filter"))
                }

                Spacer(minLength: 0)

                HStack(spacing: 6) {
                    shortcutHintBadges
                    Button {
                        dismiss(false)
                        coordinator.showSettings(module: .switcher)
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.8))
                            .frame(width: 28, height: 28)
                            .background(dark ? Color.white.opacity(0.09) : Color.black.opacity(0.055), in: Circle())
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                    .help(state.text("窗口切换设置…", "Window switcher settings…"))

                    Menu {
                        Button { refresh() } label: { Label(state.text("刷新窗口", "Refresh windows"), systemImage: "arrow.clockwise") }
                        Divider()
                        Button { coordinator.windows.minimizeAllOnPointerDisplay(); model.pinInput("minimize-all") } label: {
                            Label(state.text("最小化此显示器的全部窗口", "Minimize all windows on this display"), systemImage: "minus.rectangle")
                        }
                        Divider()
                        Button { dismiss(false); coordinator.showSettings(module: .switcher) } label: {
                            Label(state.text("窗口切换设置…", "Window switcher settings…"), systemImage: "gearshape")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.8))
                            .frame(width: 28, height: 28)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 28, height: 28)
                    .background(dark ? Color.white.opacity(0.09) : Color.black.opacity(0.055), in: Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6))
                    .help(state.text("更多操作", "More actions"))
                }
            }
        }
    }

    @ViewBuilder
    private var shortcutHintBadges: some View {
        let combo = state.shortcut(.switcher)
        HStack(spacing: 4) {
            if !model.query.isEmpty || model.inputPinned {
                switcherKeycap("↩")
                Text(state.text("切换", "to switch"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(secondaryInk)
            } else if combo.isBound {
                switcherKeycap(combo.display)
                Text(state.text("切换", "to switch"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(secondaryInk)
            }
        }
        .padding(.trailing, 4)
    }

    private func switcherKeycap(_ text: String) -> some View {
        let dark = colorScheme == .dark
        return Text(text)
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(primaryInk)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(dark ? Color.white.opacity(0.11) : Color.white.opacity(0.72), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(dark ? Color.white.opacity(0.18) : Color.black.opacity(0.12), lineWidth: 0.6))
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: model.loading ? "hourglass" : "macwindow")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(secondaryInk)
            Text(model.loading ? state.text("正在读取窗口…", "Loading windows…") : state.text("没有匹配的窗口", "No matching windows"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(primaryInk)
            if !model.loading {
                Text(state.text("清空搜索或切换应用筛选；最小化、隐藏窗口可在设置中启用。", "Clear the search or app filter. Minimized and hidden windows can be enabled in settings."))
                    .font(.system(size: 12))
                    .foregroundStyle(secondaryInk)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(secondaryInk)
                Text(state.text("\(model.items.count) 个窗口", "\(model.items.count) windows"))
                    .monospacedDigit()
            }
            if let hint = model.closeHint {
                Text(hint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.16), in: Capsule())
                    .transition(.opacity)
            }
            Spacer(minLength: 12)
            Text(state.text("↩ 切换 · ⌘W 关闭 · Esc 退出", "↩ switch · ⌘W close · Esc dismiss"))
                .lineLimit(1)
                .foregroundStyle(secondaryInk)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(secondaryInk)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: model.closeHint)
    }
    private func refresh() {
        let session = model.session
        Task {
            model.loading = true
            await coordinator.windows.refresh()
            guard model.isCurrent(session) else { return }
            model.update(coordinator.windows.filtered()); model.loading = false
        }
    }
    private func activate(_ id: String? = nil) {
        if let id { model.select(id: id) }
        guard let window = model.selected else { return }
        preview.hide()
        // No focus restoration here: the target window is about to take focus.
        coordinator.dismissSwitcher(restoreFocus: false)
        coordinator.windows.focus(window)
    }
    /// One grid cell. The placeholder branch exists only for the bench-only isolation
    /// switch that measures grid layout without card content.
    @ViewBuilder private func switcherCell(_ window: HubWindow, ordinal: Int, selected: Bool) -> some View {
        if BenchConfig.flag("DESKTOPHUB_BENCH_NO_CARDS") != nil {
            Color.primary.opacity(0.05)
                .frame(width: 220, height: 140)
                .clipShape(.rect(cornerRadius: 12))
        } else {
            SwitcherWindowCard(window: window, ordinal: ordinal, selected: selected,
                               selectionHalo: selectionHalo,
                               coordinator: coordinator, state: state, model: model, preview: preview,
                               activate: { activate(window.id) },
                               close: { coordinator.closeInSwitcher(window, model: model) },
                               minimize: { coordinator.windows.minimize(window) })
        }
    }

    private func focusAfterPresentation() {
        // Acceptance-only isolation: lets the cold-open measurement separate the cost of
        // focus handling from layout. Never set in a normal launch (see BenchConfig).
        if BenchConfig.flag("DESKTOPHUB_BENCH_NO_FOCUS") != nil { return }
        // Hosting views may attach after the window's didBecomeKey callback.
        // Change the focus request once the view has actually appeared.
        DispatchQueue.main.async {
            guard model.isPresented else { return }
            model.focusRevision += 1
            ensureSearchFocus()
            commitReleasedModifiersIfNeeded()
        }
    }
    /// Focus is a race, not a setting.
    ///
    /// Activation is asynchronous: the field can be asked to become first responder while
    /// the panel is not yet the key window, and the request is dropped. Being the first
    /// responder is not enough either — an editor installed on a window that never became
    /// key receives no keystrokes, which is how a later open could swallow a paste. So the
    /// retry stops only when this window is key *and* the field owns its editor, and it is
    /// bounded because a tree search per tick cost more than the layout it fought with.
    private func ensureSearchFocus(attempt: Int = 0) {
        guard model.isPresented, let window = hostWindow else { return }
        guard let field = window.contentView?.firstDescendant(of: NSSearchField.self) else { return }
        if window.isKeyWindow, window.firstResponder === field.currentEditor() { return }
        if !window.isKeyWindow {
            window.makeKey()
            HubSettingsWindow.activateForOverlay()
        }
        window.makeFirstResponder(field)
        guard attempt < 4 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(attempt == 0 ? 40 : 80)) {
            guard model.isPresented, let window = hostWindow,
                  !(window.firstResponder is NSTextView) || window.firstResponder === field.currentEditor()
            else { return }
            ensureSearchFocus(attempt: attempt + 1)
        }
    }
    private func commitReleasedModifiersIfNeeded() {
        // A quick physical release can precede the first monitor or the first
        // cold inventory. Reconcile it when the view/list becomes ready.
        guard model.canCommitRelease else { return }
        let flags = NSEvent.modifierFlags
        guard flags.intersection(model.releaseModifiers).isEmpty else { return }
        if model.selected != nil { activate() }
        else if !model.loading { dismiss(true) }
    }
    private func startInput() {
        guard input.local == nil else { return }
        model.endInput = { [weak input] in input?.stop() }
        input.local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            guard model.isPresented, hostWindow?.isVisible == true else { return event }
            if event.type == .flagsChanged {
                if editingMarkedText() { model.pinInput("marked-text-flags") }
                if model.shouldCommitRelease(event.modifierFlags) {
                    activate(); return nil
                }
                return event
            }
            guard event.window === hostWindow else { return event }
            // IME composition and candidate selection belong to the field editor.
            if editingMarkedText() { model.pinInput("marked-text-key"); return event }
            if event.modifierFlags.contains(.command) {
                switch event.keyCode {
                case 3, 1: model.focusSearch(); return nil
                case 13, 2: if let selected = model.selected { coordinator.closeInSwitcher(selected, model: model) }; return nil
                case 46: if let selected = model.selected { coordinator.windows.minimize(selected) }; return nil
                default: return event
                }
            }
            if state.preferences.switcherNumberKeys && model.query.isEmpty,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
               let number = Int(event.charactersIgnoringModifiers ?? ""), (1...9).contains(number), model.items.indices.contains(number - 1) {
                model.select(number - 1); activate(); return nil
            }
            // Tab cycles the grid even while the search field has the focus. Handing it to
            // the field editor made the key-view loop take it instead: the first press moved
            // focus once and the panel stopped cycling, which reads as a broken switcher.
            // Tab is not text, so nothing is lost by taking it here.
            // Option is deliberately allowed: the switcher's own shortcut is ⌥Tab, and a
            // person who is still holding the modifier while the key repeats must keep
            // cycling instead of having the repeats dropped on the floor.
            if event.keyCode == 48,
               event.modifierFlags.intersection([.command, .control]).isEmpty {
                model.move(event.modifierFlags.contains(.shift) ? -1 : 1); return nil
            }
            if hostWindow?.firstResponder is NSTextView { return event }
            switch event.keyCode {
            case 53: dismiss(true); return nil
            case 36, 76: activate(); return nil
            case 48: model.move(event.modifierFlags.contains(.shift) ? -1 : 1); return nil
            case 123: model.move(-1); return nil
            case 124: model.move(1); return nil
            case 126: model.moveRow(-1); return nil
            case 125: model.moveRow(1); return nil
            default: return event
            }
        }
        // The panel can be shown while another app is still frontmost (activation is
        // asynchronous). A local monitor would then never see the modifier release, and
        // the "release to switch" gesture would silently do nothing. The global monitor
        // is passive — it observes, it does not swallow.
        input.global = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged]) { event in
            Task { @MainActor in
                guard model.isPresented, model.canCommitRelease else { return }
                if model.shouldCommitRelease(event.modifierFlags) { activate() }
            }
        }
        if PerfLog.enabled {
            // Diagnostic only: proves whether a synthetic pointer move reaches the panel
            // at all, which is the difference between a tracking bug and a harness limit.
            input.mouse = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { event in
                PerfLog.mark("switcher.mousemove", "x=\(Int(event.locationInWindow.x)) y=\(Int(event.locationInWindow.y))")
                return event
            }
        }
        input.deactivation = NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification).sink { _ in
            // The user moved to another app; activating the origin app here would take
            // focus away from the app they just chose.
            if model.isPresented { dismiss(false) }
        }
    }
    private func editingMarkedText() -> Bool {
        (hostWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }
    private func stopInput() {
        input.stop(); model.releaseModifiers = []
    }
}

/// NSTextInputClient/field-editor owns text, selection, paste and Chinese marked
/// text. The old key monitor appended `event.characters` before IME could commit.
private final class SwitcherNativeSearchField: NSSearchField {
    var shouldFocus: (() -> Bool)?
    private var keyObserver: NSObjectProtocol?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        guard let window else { keyObserver = nil; return }
        window.initialFirstResponder = self
        DispatchQueue.main.async { [weak self] in
            guard let self, self.shouldFocus?() == true, let window = self.window, window.isKeyWindow else { return }
            window.makeFirstResponder(self)
        }
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let target = note.object as? NSWindow, target === self.window, self.shouldFocus?() == true else { return }
            // Native activation can replace a first responder assigned before
            // the borderless panel becomes key. Focus after that handshake.
            target.makeFirstResponder(self)
        }
    }
    deinit { if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) } }
}

private struct SwitcherSearchField: NSViewRepresentable {
    @ObservedObject var model: SwitcherModel
    let placeholder: String
    let dark: Bool
    var move: (Int) -> Void
    var moveRow: (Int) -> Void
    var activate: () -> Void
    var dismiss: (Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = SwitcherNativeSearchField(); field.delegate = context.coordinator
        field.shouldFocus = { [weak model] in model?.isPresented == true }
        field.font = .systemFont(ofSize: 13)
        field.focusRingType = .none
        field.isBordered = false; field.drawsBackground = false
        if let cell = field.cell as? NSSearchFieldCell {
            cell.searchButtonCell = nil
            cell.cancelButtonCell = nil
        }
        applyAppearance(to: field)
        field.setAccessibilityIdentifier("switcher.search")
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        applyAppearance(to: field)
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true, field.stringValue != model.query { field.stringValue = model.query }
        if model.isPresented && context.coordinator.focusRevision != model.focusRevision {
            context.coordinator.focusRevision = model.focusRevision
            // Updating the view tree is not a reason to re-assert focus: the field is
            // usually already the first responder, and asking again costs another update.
            if field.window?.firstResponder !== field.currentEditor() {
                DispatchQueue.main.async { [weak field] in
                    guard let field, model.isPresented, field.window?.firstResponder is NSTextView == false else { return }
                    field.window?.makeFirstResponder(field)
                }
            }
        }
    }
    private func applyAppearance(to field: NSSearchField) {
        field.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        field.textColor = dark ? .white : .labelColor
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: dark ? NSColor.white.withAlphaComponent(0.48) : NSColor.secondaryLabelColor,
                .font: NSFont.systemFont(ofSize: 13)
            ]
        )
    }
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SwitcherSearchField
        var focusRevision = -1
        init(_ parent: SwitcherSearchField) { self.parent = parent }
        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField else { return }
            if (field.currentEditor() as? NSTextView)?.hasMarkedText() == true {
                // The composition is not a query yet, but the session now belongs to
                // the text field: releasing the hotkey must not switch windows.
                PerfLog.mark("switcher.pin.marked", "value=\(field.stringValue.debugDescription) selection=\(field.currentEditor().map { ($0 as! NSTextView).selectedRange().debugDescription } ?? "-")")
                parent.model.pinInput("search-marked-text")
                return
            }
            parent.model.query = field.stringValue
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch NSStringFromSelector(selector) {
            case "moveUp:": parent.moveRow(-1)
            case "moveDown:": parent.moveRow(1)
            case "moveLeft:": guard parent.model.query.isEmpty else { return false }; parent.move(-1)
            case "moveRight:": guard parent.model.query.isEmpty else { return false }; parent.move(1)
            case "insertTab:": parent.move(1)
            case "insertBacktab:": parent.move(-1)
            case "insertNewline:": parent.activate()
            case "cancelOperation:": parent.dismiss(true)
            default: return false
            }
            return true
        }
    }
}

private struct SwitcherWindowCard: View {
    let window: HubWindow
    let ordinal: Int
    let selected: Bool
    let selectionHalo: Namespace.ID
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    @ObservedObject var model: SwitcherModel
    @ObservedObject var preview: SwitcherPreviewController
    var activate: () -> Void
    var close: () -> Void
    var minimize: () -> Void
    @State private var image: NSImage?
    @State private var loading = false
    @State private var hovered = false
    @State private var expanded = false
    @State private var hoverTask: Task<Void, Never>?
    /// Bumped only when this card *becomes* the selected one. The thumbnail task keys off
    /// this instead of `selected` so deselecting — which happens on every arrow key — does
    /// not cancel and restart a capture that is already in flight.
    @State private var liveToken = 0
    @State private var cardFrame: CGRect = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    private var exiting: Bool { model.isClosing(window.id) }
    private var previewHeight: CGFloat {
        switch state.preferences.switcherCardSize {
        case "small": return 102
        case "large": return 156
        default: return 124
        }
    }
    /// Acceptance-only isolation of icon preparation (see BenchConfig).
    @ViewBuilder private func cardAppIcon(size: CGFloat) -> some View {
        if BenchConfig.flag("DESKTOPHUB_BENCH_NO_ICON") == nil {
            // Rows draw at 17–32 pt; the 64 px raster is enough and costs less per row-mount
            // than downscaling the 192 px one. The bench flag restores the old raster for A/B.
            AsyncFileImage(url: window.appURL, smallIcon: BenchConfig.flag("DESKTOPHUB_BENCH_LARGE_ICON") == nil)
                .frame(width: size, height: size)
        } else {
            Color.clear.frame(width: size, height: size)
        }
    }

    /// Acceptance-only isolation of the per-card frame reporter (see BenchConfig).
    @ViewBuilder private var cardFrameReporter: some View {
        if BenchConfig.flag("DESKTOPHUB_BENCH_NO_CARDFRAME") == nil {
            SwitcherCardFrame { rect in cardFrame = rect; model.noteCardFrame(rect, id: window.id) }
        } else {
            Color.clear
        }
    }

    var body: some View {
        let dark = colorScheme == .dark
        let showActions = selected || hovered
        VStack(spacing: 7) {
            ZStack {
                thumbnailStage(dark: dark)
                if state.preferences.previews && image != nil {
                    overlappingAppBadge(dark: dark)
                }
                actionPills(showActions: showActions)
                statusBadges(dark: dark)
            }
            cardTitleButton
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 7)
        .background(cardBackground(dark: dark))
        .scaleEffect(cardScale, anchor: .center)
        .zIndex(selected ? 2 : hovered ? 1 : 0)
        // Opening sets the selection while the panel is still transparent. A spring
        // here is the card, and the whole grid, sliding after the shortcut.
        .animation(reduceMotion || !model.animatesSelection ? nil : .spring(response: 0.22, dampingFraction: 0.82), value: selected)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
        .background(cardFrameReporter)
        .opacity(exiting ? 0 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: exitFade), value: exiting)
        .allowsHitTesting(!exiting)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(window.appName.isEmpty ? window.title : "\(window.appName) \(window.title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction { activate() }
        .accessibilityIdentifier("switcher.window.\(window.id)")
        .task(id: "\(window.id)-\(window.title)-\(state.preferences.previews)-\(liveToken)-\(expanded)") {
            let session = model.session
            // The hidden panel fills this buffer before the shortcut. Gating on
            // isPresented made every open start from empty cards and then pop the images in.
            guard state.preferences.previews, model.session == session else { return }
            if image == nil { loading = true }
            var refresh = false
            repeat {
                let priority: PreviewScheduler.Priority = expanded ? .expanded : selected ? .selected : .visible
                PerfLog.mark("switcher.card.task.begin", "id=\(window.id) sel=\(selected ? 1 : 0)")
                let next = await coordinator.windows.thumbnail(window, pixelWidth: expanded ? 1120 : 480,
                                                               refresh: refresh, priority: priority, session: session)
                guard !Task.isCancelled, model.session == session else { return }
                PerfLog.mark("switcher.card.task.end", "id=\(window.id)")
                if let next {
                    image = next
                    PerfLog.mark("switcher.preview.first", "id=\(window.id)")
                }
                loading = false
                guard model.isPresented, selected || expanded else { return }
                try? await Task.sleep(for: .milliseconds(750))
                refresh = true
            } while !Task.isCancelled && model.session == session && model.isPresented
        }
        .onHover { hovering in
            hovered = hovering
            PerfLog.mark("switcher.hover", "in=\(hovering ? 1 : 0) app=\(window.bundleID) image=\(image == nil ? 0 : 1) enabled=\(state.preferences.switcherHoverPreview ? 1 : 0)")
            if hovering { schedulePreview() }
            else { hoverTask?.cancel(); hoverTask = nil; preview.pointerLeft(card: cardFrame) }
        }
        .onChange(of: image) { _, next in
            PerfLog.mark("switcher.card.image", "id=\(window.id) loaded=\(next == nil ? 0 : 1)")
            if hovered && !expanded && hoverTask == nil { schedulePreview() }
        }
        .onChange(of: selected) { _, isSelected in
            // The opening selection is applied before the panel is shown. Restarting
            // the capture there replaced a finished thumbnail with a spinner.
            guard isSelected, model.animatesSelection else { return }
            liveToken += 1
            if expanded { preview.update(image: image, window: window, caption: model.cardCaption(for: window)) }
        }
        .onChange(of: model.isPresented) { _, shown in
            if !shown { hoverTask?.cancel(); hoverTask = nil; expanded = false; preview.hide() }
        }
        .onDisappear { hoverTask?.cancel(); preview.hide(window: window) }
    }

    /// The thumbnail drops out in one frame only while the dust is actually up. Otherwise
    /// a 16 ms fade is just the card popping, which is what a missed overlay looked like.
    private var exitFade: Double {
        model.isDissolving(window.id) ? 0.016 : Double(SwitcherModel.Exit.fade) / 1000
    }
    private var cardScale: CGFloat {
        if reduceMotion || !model.animatesSelection { return 1.0 }
        if exiting { return state.preferences.switcherCloseAnimation == "fragments" ? 1 : 0.92 }
        if selected { return 1.032 }
        if hovered { return 1.012 }
        return 1.0
    }

    private func thumbnailStage(dark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let fill: Color = dark ? Color.white.opacity(0.065) : Color.black.opacity(0.055)
        let strokeColor: Color = dark
            ? Color.white.opacity(selected ? 0.30 : (hovered ? 0.18 : 0.10))
            : Color.black.opacity(selected ? 0.14 : (hovered ? 0.10 : 0.06))
        return Button(action: activate) {
            ZStack {
                shape.fill(fill)
                if state.preferences.previews {
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .padding(4)
                            .shadow(color: .black.opacity(dark ? 0.32 : 0.16), radius: 5, y: 2)
                    } else if loading {
                        ProgressView().controlSize(.small)
                    } else {
                        VStack(spacing: 6) {
                            cardAppIcon(size: 38)
                            Text(window.appName)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(dark ? Color.white.opacity(0.72) : Color.black.opacity(0.60))
                                .lineLimit(1)
                        }
                        .padding(8)
                    }
                } else {
                    VStack(spacing: 8) {
                        cardAppIcon(size: 40)
                        Text(window.appName)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(dark ? Color.white.opacity(0.78) : Color.black.opacity(0.65))
                            .lineLimit(1)
                    }
                    .padding(10)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: state.preferences.previews ? previewHeight : 88)
            .overlay(shape.strokeBorder(strokeColor, lineWidth: selected ? 1.0 : 0.6))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
    }

    private func overlappingAppBadge(dark: Bool) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                cardAppIcon(size: 28)
                    .shadow(color: .black.opacity(dark ? 0.50 : 0.25), radius: 4, y: 2)
                    .padding(6)
            }
        }
        .allowsHitTesting(false)
    }

    private func actionPills(showActions: Bool) -> some View {
        VStack {
            HStack(spacing: 4) {
                Button(action: close) {
                    ZStack {
                        Circle()
                            .fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                            .frame(width: 19, height: 19)
                            .overlay(Circle().strokeBorder(.white.opacity(0.32), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.28), radius: 3, y: 1)
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(state.text("关闭窗口", "Close window"))
                .accessibilityLabel(state.text("关闭窗口", "Close window"))
                .accessibilityIdentifier("switcher.close.\(window.id)")

                Button(action: minimize) {
                    ZStack {
                        Circle()
                            .fill(Color(red: 0.99, green: 0.74, blue: 0.18))
                            .frame(width: 19, height: 19)
                            .overlay(Circle().strokeBorder(.white.opacity(0.32), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.28), radius: 3, y: 1)
                        Image(systemName: "minus")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.black.opacity(0.72))
                    }
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(state.text("最小化窗口", "Minimize window"))

                Spacer(minLength: 0)
            }
            .padding(.leading, 5)
            .padding(.top, 5)
            .opacity(showActions ? 1 : 0)
            .scaleEffect(showActions ? 1 : 0.82)
            .allowsHitTesting(showActions)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: showActions)
            Spacer(minLength: 0)
        }
    }

    private func statusBadges(dark: Bool) -> some View {
        VStack {
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                if window.minimized {
                    Image(systemName: "minus.square.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.55), in: Capsule())
                }
                if window.hidden {
                    Image(systemName: "eye.slash.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.55), in: Capsule())
                }
                if state.preferences.switcherNumberKeys && ordinal <= 9 {
                    Text("\(ordinal)")
                        .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(dark ? Color.white.opacity(0.92) : Color.primary.opacity(0.85))
                        .frame(minWidth: 18, minHeight: 18)
                        .padding(.horizontal, 3)
                        .background(dark ? Color.black.opacity(0.55) : Color.white.opacity(0.82), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                }
            }
            .padding(.trailing, 7)
            .padding(.top, 7)
            Spacer(minLength: 0)
        }
        .allowsHitTesting(false)
    }

    private var cardTitleButton: some View {
        let dark = colorScheme == .dark
        let ink: Color = dark
            ? Color.white.opacity(selected ? 0.96 : 0.78)
            : Color.black.opacity(selected ? 0.90 : 0.74)
        return Button(action: activate) {
            Text(model.cardCaption(for: window))
                .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 4)
        }
        .buttonStyle(.plain)
    }
    @ViewBuilder
    private func cardBackground(dark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        if selected {
            let fillColors: [Color] = dark
                ? [Color.white.opacity(0.20), Color.white.opacity(0.10)]
                : [Color.white.opacity(0.78), Color.white.opacity(0.50)]
            let strokeColors: [Color] = dark
                ? [Color.white.opacity(0.72), Color.white.opacity(0.28)]
                : [Color.accentColor.opacity(0.82), Color.accentColor.opacity(0.62)]
            shape
                .fill(LinearGradient(colors: fillColors, startPoint: .top, endPoint: .bottom))
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(colors: strokeColors, startPoint: .top, endPoint: .bottom),
                        lineWidth: 1.8
                    )
                )
                .shadow(color: dark ? .white.opacity(0.12) : Color.accentColor.opacity(0.18), radius: 10, y: 2)
                .shadow(color: .black.opacity(dark ? 0.34 : 0.10), radius: 10, y: 5)
                .matchedGeometryEffect(id: "selectionHalo", in: selectionHalo)
        } else if hovered {
            shape
                .fill(dark ? Color.white.opacity(0.08) : Color.white.opacity(0.42))
                .overlay(
                    shape.strokeBorder(dark ? Color.white.opacity(0.20) : Color.black.opacity(0.10), lineWidth: 0.8)
                )
        }
    }

    private func schedulePreview() {
        hoverTask?.cancel()
        hoverTask = nil
        guard state.preferences.switcherHoverPreview, state.preferences.previews, image != nil else {
            PerfLog.mark("switcher.hover.skip", "app=\(window.bundleID) image=\(image == nil ? 0 : 1) previews=\(state.preferences.previews ? 1 : 0)")
            return
        }
        let session = model.session
        hoverTask = Task {
            try? await Task.sleep(for: .seconds(state.preferences.switcherPreviewDelay))
            guard !Task.isCancelled, model.isCurrent(session), hovered else { return }
            expanded = true
            preview.show(window: window, image: image, card: cardFrame, caption: model.cardCaption(for: window))
            let large = await coordinator.windows.thumbnail(window, pixelWidth: 1120, priority: .expanded, session: session)
            guard !Task.isCancelled, model.isCurrent(session), hovered, let large else { return }
            preview.update(image: large, window: window, caption: model.cardCaption(for: window))
        }
    }
}

/// Reports the card's screen rectangle so the floating preview can be placed beside it
/// instead of on top of it. Reported asynchronously: writing SwiftUI state during layout
/// would mutate the view tree mid-update.
private struct SwitcherCardFrame: NSViewRepresentable {
    var onChange: (CGRect) -> Void
    func makeNSView(context: Context) -> FrameView {
        let view = FrameView(); view.onChange = onChange; return view
    }
    func updateNSView(_ view: FrameView, context: Context) { view.onChange = onChange }
    /// Reports the card's screen rectangle whenever it can have changed.
    ///
    /// `layout()` alone was not enough: the grid reorders after the inventory arrives
    /// (MRU), and SwiftUI moves the existing views without laying them out again, so a
    /// card kept the rectangle of the slot it used to occupy. A stale rectangle is worse
    /// than no rectangle — the hover preview and the acceptance run would both aim at a
    /// neighbouring card.
    final class FrameView: NSView {
        var onChange: ((CGRect) -> Void)?
        private var windowObservers: [NSObjectProtocol] = []
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(changed),
                                                   name: NSView.frameDidChangeNotification, object: self)
        }
        required init?(coder: NSCoder) { nil }
        deinit { NotificationCenter.default.removeObserver(self) }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
            windowObservers = []
            guard let window else { return }
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
                windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.report()
                })
            }
            report()
        }
        override func layout() { super.layout(); report() }
        @objc private func changed() { report() }
        private func report() {
            guard let window, window.isVisible else { return }
            let rect = window.convertToScreen(convert(bounds, to: nil))
            DispatchQueue.main.async { [weak self] in self?.onChange?(rect) }
        }
    }
}

/// One floating panel for the enlarged preview. It sits beside the hovered card, never
/// over it, is clamped to the visible frame of its display, and stays open while the
/// pointer moves into it — a popover anchored to the card would either cover the card or
/// close the moment the pointer left it.
@MainActor
final class SwitcherPreviewController: ObservableObject {
    private var panel: SwitcherPreviewPanel?
    private var imageView: NSImageView?
    private var titleLabel: NSTextField?
    private var iconView: NSImageView?
    private var hideWork: DispatchWorkItem?
    private var watch: Task<Void, Never>?
    private var card: CGRect = .zero
    private var currentWindowID: String?

    func show(window: HubWindow, image: NSImage?, card: CGRect, caption: String) {
        PerfLog.mark("switcher.hover.show", "app=\(window.bundleID) image=\(image == nil ? 0 : 1) card=\(Int(card.width))x\(Int(card.height))")
        guard let image, card.width > 0 else { return }
        hideWork?.cancel(); hideWork = nil
        self.card = card; currentWindowID = window.id
        let panel = self.panel ?? makePanel()
        self.panel = panel
        imageView?.image = image
        titleLabel?.stringValue = caption
        iconView?.image = window.appURL.map { NSWorkspace.shared.icon(forFile: $0.path) }
        position(panel, card: card, image: image)
        panel.orderFrontRegardless()
        startWatching()
        // The window server may constrain the frame while ordering it in; re-apply so
        // the size that was computed from the screen is the size that is shown.
        position(panel, card: card, image: image)
    }
    func update(image: NSImage?, window: HubWindow, caption: String) {
        guard let panel, panel.isVisible, window.id == currentWindowID, let image else { return }
        imageView?.image = image
        titleLabel?.stringValue = caption
        position(panel, card: card, image: image)
    }
    func pointerLeft(card: CGRect) {
        scheduleHide()
    }
    func pointerEntered() { hideWork?.cancel(); hideWork = nil }
    func pointerLeftPanel() { scheduleHide() }
    func hide() {
        hideWork?.cancel(); hideWork = nil
        watch?.cancel(); watch = nil
        panel?.orderOut(nil); currentWindowID = nil
    }
    /// Hover exit alone is not enough: a fast pointer move can leave the card without a
    /// matching exit event (SwiftUI only sees the next event inside the window), and the
    /// preview would stay on screen over unrelated windows. Two consecutive samples
    /// outside both rectangles are a reliable "the pointer is gone".
    private func startWatching() {
        watch?.cancel()
        watch = Task { [weak self] in
            var outside = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, let panel = self.panel, panel.isVisible else { return }
                let pointer = NSEvent.mouseLocation
                if self.card.contains(pointer) || panel.frame.contains(pointer) { outside = 0 }
                else {
                    outside += 1
                    if outside >= 2 { self.hide(); return }
                }
            }
        }
    }
    func hide(window: HubWindow) {
        guard window.id == currentWindowID else { return }
        hide()
    }
    private func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let pointer = NSEvent.mouseLocation
            if let panel = self.panel, panel.isVisible, panel.frame.contains(pointer) { return }
            if self.card.contains(pointer) { return }
            self.hide()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180), execute: work)
    }
    private func makePanel() -> SwitcherPreviewPanel {
        let panel = SwitcherPreviewPanel()
        let content = SwitcherPreviewHoverView(frame: NSRect(x: 0, y: 0, width: 580, height: 400))
        content.autoresizingMask = [.width, .height]
        content.wantsLayer = true
        content.layer?.cornerRadius = 18
        content.layer?.masksToBounds = true

        let glass = NSGlassEffectView(frame: content.bounds)
        glass.autoresizingMask = [.width, .height]
        glass.cornerRadius = 18
        glass.style = .regular

        let icon = NSImageView(frame: NSRect(x: 12, y: content.bounds.height - 28, width: 18, height: 18))
        icon.autoresizingMask = [.minYMargin]
        icon.imageScaling = .scaleProportionallyUpOrDown

        let title = NSTextField(labelWithString: "")
        title.frame = NSRect(x: 36, y: content.bounds.height - 27, width: content.bounds.width - 48, height: 16)
        title.autoresizingMask = [.width, .minYMargin]
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingTail

        let view = NSImageView(frame: NSRect(x: 10, y: 10, width: content.bounds.width - 20, height: content.bounds.height - 44))
        view.autoresizingMask = [.width, .height]
        view.imageScaling = .scaleProportionallyUpOrDown
        view.wantsLayer = true
        view.layer?.cornerRadius = 10
        view.layer?.masksToBounds = true

        glass.addSubview(icon)
        glass.addSubview(title)
        glass.addSubview(view)
        content.addSubview(glass)
        content.onHover = { [weak self] inside in
            if inside { self?.pointerEntered() } else { self?.pointerLeftPanel() }
        }
        panel.contentView = content
        imageView = view
        titleLabel = title
        iconView = icon
        return panel
    }
    private func position(_ panel: NSPanel, card: CGRect, image: NSImage) {
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: card.midX, y: card.midY)) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        let aspect = image.size.height > 0 ? image.size.width / image.size.height : 16.0 / 10.0
        var width = min(560, visible.width - 32)
        var height = width / max(0.4, aspect)
        if height > min(380, visible.height - 32) { height = min(380, visible.height - 32); width = height * aspect }
        let gap: CGFloat = 12
        var x = card.maxX + gap
        if x + width > visible.maxX { x = card.minX - gap - width }
        if x < visible.minX { x = min(max(visible.minX + 8, card.midX - width / 2), visible.maxX - width - 8) }
        let y = min(max(visible.minY + 8, card.midY - height / 2), visible.maxY - height - 8)
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}

final class SwitcherPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 560, height: 350), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }
}

private final class SwitcherPreviewHoverView: NSView {
    var onHover: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

extension NSView {
    /// Depth-first search for the first subview of a type. Used to reach the search
    /// field the hosting view owns, so focus can be re-asserted after activation.
    func firstDescendant<T: NSView>(of type: T.Type) -> T? {
        for subview in subviews {
            if let match = subview as? T { return match }
            if let match = subview.firstDescendant(of: type) { return match }
        }
        return nil
    }
}

extension NSEvent.ModifierFlags {
    /// `ShortcutModifiers` stores Carbon's masks (⌘ = 256), which are not the
    /// `NSEvent.ModifierFlags` bits (⌘ = 1 << 20). Converting through `rawValue` would
    /// produce an empty or wrong set and silently disable release-to-confirm.
    init(shortcut: ShortcutModifiers) {
        var flags: NSEvent.ModifierFlags = []
        if shortcut.contains(.command) { flags.insert(.command) }
        if shortcut.contains(.option) { flags.insert(.option) }
        if shortcut.contains(.control) { flags.insert(.control) }
        if shortcut.contains(.shift) { flags.insert(.shift) }
        self = flags
    }
}

// MARK: - Liquid Glass Stage & Floating App Dock

/// Pure native macOS 26/27 Liquid Glass stage for the window switcher: follows the system's
/// Light / Dark appearance cleanly with zero muddy opaque slab or rectangular window corners.
private struct SwitcherGlassStage: ViewModifier {
    let reduceTransparency: Bool
    let dark: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.8))
                .shadow(color: .black.opacity(dark ? 0.42 : 0.18), radius: 24, y: 10)
        } else {
            content
                .glassEffect(.regular, in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: dark
                                ? [.white.opacity(0.28), .white.opacity(0.08), .white.opacity(0.14)]
                                : [.white.opacity(0.88), .black.opacity(0.08), .white.opacity(0.45)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
                )
                .shadow(color: .black.opacity(dark ? 0.42 : 0.16), radius: 26, y: 12)
        }
    }
}

/// Floating Liquid Glass App Dock pill beneath the switcher stage. Every icon is centered
/// vertically inside the capsule with equal top/bottom padding; the active indicator dot
/// overlays cleanly near the lower edge without pushing icons upward.
private struct SwitcherAppDock: View {
    @ObservedObject var state: HubState
    @ObservedObject var model: SwitcherModel
    let reduceMotion: Bool
    let reduceTransparency: Bool
    let dark: Bool
    @State private var hoveredID: String?

    var body: some View {
        Group {
            if model.applications.count > 12 {
                ScrollView(.horizontal, showsIndicators: false) {
                    dockItems
                }
                .frame(maxWidth: 720)
            } else {
                dockItems
            }
        }
        .modifier(SwitcherDockCapsule(reduceTransparency: reduceTransparency, dark: dark))
    }

    private var dockItems: some View {
        HStack(alignment: .center, spacing: 6) {
            allButton
            Rectangle()
                .fill(Color.primary.opacity(0.16))
                .frame(width: 0.8, height: 22)
                .padding(.horizontal, 2)
            ForEach(model.applications) { app in
                appIconButton(app)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var allButton: some View {
        let active = model.appFilter == nil
        let hovered = hoveredID == "__all__"
        return Button { model.appFilter = nil } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        active
                            ? (dark ? Color.white.opacity(0.20) : Color.accentColor.opacity(0.16))
                            : Color.primary.opacity(hovered ? 0.10 : 0.04)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                active ? Color.accentColor.opacity(dark ? 0.65 : 0.55) : Color.primary.opacity(0.10),
                                lineWidth: active ? 1 : 0.6
                            )
                    )
                    .frame(width: 34, height: 34)
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(active ? (dark ? Color.white : Color.accentColor) : .primary.opacity(0.72))
            }
            .overlay(alignment: .bottom) {
                if active {
                    Circle()
                        .fill(dark ? Color.white : Color.accentColor)
                        .frame(width: 4, height: 4)
                        .offset(y: 6)
                }
            }
            .scaleEffect(hovered && !reduceMotion ? 1.12 : 1.0, anchor: .center)
            .animation(reduceMotion ? nil : .spring(response: 0.2, dampingFraction: 0.75), value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hoveredID = $0 ? "__all__" : (hoveredID == "__all__" ? nil : hoveredID) }
        .help(state.text("全部应用（\(model.source.count)）", "All apps (\(model.source.count))"))
        .accessibilityLabel(state.text("全部应用", "All apps"))
    }

    private func appIconButton(_ app: HubWindow) -> some View {
        let active = model.appFilter == app.bundleID
        let hovered = hoveredID == app.bundleID
        let count = model.count(for: app.bundleID)
        return Button {
            model.appFilter = active ? nil : app.bundleID
        } label: {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    if active || hovered {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(active ? (dark ? Color.white.opacity(0.20) : Color.accentColor.opacity(0.15)) : Color.primary.opacity(0.08))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(active ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.12), lineWidth: active ? 1 : 0.6)
                            )
                            .frame(width: 34, height: 34)
                    }
                    if let url = app.appURL {
                        AsyncFileImage(url: url, smallIcon: true)
                            .frame(width: 28, height: 28)
                            .shadow(color: .black.opacity(dark ? 0.35 : 0.16), radius: 2.5, y: 1)
                    } else {
                        Image(systemName: "app.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 34, height: 34)

                if count > 1 {
                    Text("\(count)")
                        .font(.system(size: 9, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Color.accentColor, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.5), lineWidth: 0.6))
                        .offset(x: 3, y: -3)
                }
            }
            .overlay(alignment: .bottom) {
                if active {
                    Circle()
                        .fill(dark ? Color.white : Color.accentColor)
                        .frame(width: 4, height: 4)
                        .offset(y: 6)
                }
            }
            .scaleEffect(hovered && !reduceMotion ? 1.15 : 1.0, anchor: .center)
            .animation(reduceMotion ? nil : .spring(response: 0.2, dampingFraction: 0.75), value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hoveredID = $0 ? app.bundleID : (hoveredID == app.bundleID ? nil : hoveredID) }
        .help("\(app.appName) (\(count))")
        .accessibilityLabel("\(app.appName), \(count)")
    }
}

private struct SwitcherDockCapsule: ViewModifier {
    let reduceTransparency: Bool
    let dark: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.8))
                .shadow(color: .black.opacity(dark ? 0.38 : 0.14), radius: 14, y: 6)
        } else {
            content
                .glassEffect(.regular, in: .capsule)
                .overlay(
                    Capsule().strokeBorder(
                        LinearGradient(
                            colors: dark
                                ? [.white.opacity(0.32), .white.opacity(0.10)]
                                : [.white.opacity(0.90), .black.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.8
                    )
                )
                .shadow(color: .black.opacity(dark ? 0.36 : 0.14), radius: 16, y: 6)
        }
    }
}
