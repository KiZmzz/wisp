import SwiftUI
import QuartzCore
import HubCore

private final class PageActivity: ObservableObject {
    @Published var active: Bool
    init(_ active: Bool) { self.active = active }
}
private struct ClassicPage<Content: View>: View {
    let content: Content
    @ObservedObject var activity: PageActivity
    var body: some View { content.accessibilityHidden(!activity.active).allowsHitTesting(activity.active) }
}

/// A bounded, three-page surface. Scroll updates move AppKit layers, not SwiftUI state.
struct ClassicPager<Content: View, Revision: Equatable>: NSViewRepresentable {
    let page: Int
    let count: Int
    let revision: Revision
    /// Highlight-only state (selection, keyboard focus, grouping target). It is compared
    /// separately from `revision` so a marquee drag or a drag preview repaints the visible
    /// page instead of rebuilding every hosted page and cancelling the page animation.
    var highlight: AnyHashable?
    let onSelection: (Int) -> Void
    @ViewBuilder var content: (Int) -> Content
    func makeNSView(context: Context) -> ClassicPagingSurface<Content, Revision> { .init(frame: .zero) }
    func updateNSView(_ view: ClassicPagingSurface<Content, Revision>, context: Context) {
        view.update(page: page, count: count, revision: revision, highlight: highlight, selection: onSelection, content: content)
    }
    static func dismantleNSView(_ nsView: ClassicPagingSurface<Content, Revision>, coordinator: ()) { nsView.stop() }
}

final class ClassicPagingSurface<Content: View, Revision: Equatable>: NSView {
    private var pages: [Int: NSHostingView<ClassicPage<Content>>] = [:]
    private let track = NSView()
    private var settleTask: Task<Void, Never>?
    private var neighborTask: Task<Void, Never>?
    private var neighborsReady = false
    private var anchor = 0
    private var count = 1
    private var revision: Revision?
    private var highlight: AnyHashable?
    private var content: ((Int) -> Content)?
    private var selection: ((Int) -> Void)?
    private let inputOwner = UUID()
    private weak var inputWindow: KeyPanel?
    private var endTask: Task<Void, Never>?
    private var motion = LauncherPageMotion()
    private var dragging = false
    private var settling = false
    private var animationGeneration = 0
    private var lastEvent = 0.0
    private var lastWheelFlip = -Double.infinity
    private var translation: CGFloat = 0
    private var requestedPage = 0
    private var verticalGesture = false
    private var gestureAxisChosen = false
    private var mouseTranslation: CGFloat = 0
    private var mouseTime = 0.0
    private lazy var clock = PagingFrameClock { [weak self] _ in
        guard let self, self.dragging else { return }
        // Trackpad deltas are already smoothed by macOS. Follow at the next display
        // refresh instead of adding another 22 ms low-pass delay behind the finger.
        self.translation = self.motion.offset
        self.setTrackTranslation(self.translation)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.masksToBounds = true
        track.wantsLayer = true; addSubview(track)
    }
    required init?(coder: NSCoder) { nil }
    func update(page: Int, count: Int, revision: Revision, highlight: AnyHashable? = nil, selection: @escaping (Int) -> Void, content: @escaping (Int) -> Content) {
        self.content = content; self.selection = selection
        let changed = self.revision != revision || self.count != count
        let highlightChanged = self.highlight != highlight
        self.revision = revision; self.highlight = highlight; self.count = max(1, count)
        let target = max(0, min(self.count - 1, page))
        requestedPage = target
        if changed {
            stopMotion(); anchor = target; reconcile(refresh: true)
        } else if target != anchor, !dragging, !settling {
            if abs(target - anchor) == 1 { settle(to: target, notify: false) }
            else { stopMotion(); anchor = target; reconcile(refresh: false) }
        } else {
            reconcile(refresh: false)
            // Only the visible page can show a highlight; neighbours are hidden from hit
            // testing and accessibility, so rebuilding them would be pure waste.
            if highlightChanged, let builder = self.content, let view = pages[anchor] {
                view.rootView = ClassicPage(content: builder(anchor), activity: view.rootView.activity)
            }
        }
        attachInputRoute()
        if !neighborsReady, neighborTask == nil {
            // Build the adjacent pages once the first one is on screen, so the first swipe
            // does not pay for two page builds. Measured: doing this at 80 ms or not at all
            // makes no difference to the first frame, so 200 ms keeps it clear of it.
            neighborTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self else { return }
                self.prepareNeighbors()
            }
        }
    }
    override func layout() {
        super.layout()
        if !settling { placePages() }
    }
    private func reconcile(refresh: Bool) {
        guard let content else { return }
        let start = PerfLog.enabled ? CFAbsoluteTimeGetCurrent() : 0
        let wanted = neighborsReady ? Set((max(0, anchor - 1)...min(count - 1, anchor + 1))) : Set([anchor])
        for id in Array(pages.keys) where !wanted.contains(id) { pages.removeValue(forKey: id)?.removeFromSuperview() }
        var built = 0
        for id in wanted {
            if let view = pages[id] {
                if refresh { view.rootView = ClassicPage(content: content(id), activity: view.rootView.activity); built += 1 }
                if view.rootView.activity.active != (id == anchor) { view.rootView.activity.active = id == anchor }
            }
            else {
                let view = NSHostingView(rootView: ClassicPage(content: content(id), activity: PageActivity(id == anchor))); view.wantsLayer = true
                view.sizingOptions = []
                pages[id] = view; track.addSubview(view); built += 1
            }
        }
        placePages()
        if PerfLog.enabled { PerfLog.since(start, "pager.reconcile", "pages=\(pages.count) built=\(built) refresh=\(refresh) anchor=\(anchor)") }
    }
    private func placePages() {
        if track.frame != bounds { track.frame = bounds }
        for (id, view) in pages {
            let frame = NSRect(x: CGFloat(id - anchor) * bounds.width, y: 0, width: bounds.width, height: bounds.height)
            if view.frame != frame { view.frame = frame }
        }
        setTrackTranslation(translation)
    }
    private func prepareNeighbors() {
        neighborTask?.cancel(); neighborTask = nil
        guard !neighborsReady else { return }
        neighborsReady = true; reconcile(refresh: false)
    }
    private func setTrackTranslation(_ value: CGFloat) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.layer?.transform = CATransform3DMakeTranslation(value, 0, 0)
        CATransaction.commit()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if inputWindow !== window { inputWindow?.releaseLauncherInput(owner: inputOwner); inputWindow = nil }
        attachInputRoute()
    }
    private func attachInputRoute() {
        guard let panel = window as? KeyPanel else { return }
        guard inputWindow !== panel || panel.launcherInputOwner == nil else { return }
        inputWindow = panel
        panel.claimLauncherInput(owner: inputOwner, cancel: { [weak self] in
            guard let self else { return }
            self.stopMotion(); self.anchor = self.requestedPage; self.reconcile(refresh: false)
        }, backgroundDrag: { [weak self] translation, ended in
            self?.handleBackgroundDrag(translation: translation, ended: ended)
        }) { [weak self] event in self?.handle(event) }
    }
    private func handleBackgroundDrag(translation: CGSize, ended: Bool) {
        guard count > 1, bounds.width > 0, !settling else { return }
        prepareNeighbors()
        if !dragging {
            guard abs(translation.width) > abs(translation.height), abs(translation.width) >= 8 else { return }
            dragging = true; verticalGesture = false; motion = .init(); mouseTranslation = 0
            mouseTime = CACurrentMediaTime(); clock.start(on: window?.screen)
        }
        let now = CACurrentMediaTime()
        let delta = translation.width - mouseTranslation
        // Mouse-up commonly repeats the last translation. Preserve the final movement's velocity.
        if abs(delta) > 0.001 {
            motion.move(by: delta, elapsed: max(0.008, now - mouseTime), width: bounds.width, page: anchor, count: count)
            mouseTime = now
        } else if ended, now - mouseTime > 0.12 {
            // Holding still before releasing is a short drag, not a fresh flick.
            motion.move(by: 0, elapsed: now - mouseTime, width: bounds.width, page: anchor, count: count)
        }
        mouseTranslation = translation.width
        if ended { finishGesture() }
    }
    override func scrollWheel(with event: NSEvent) { handle(event) }
    override func swipe(with event: NSEvent) { handle(event) }
    private func handle(_ event: NSEvent) {
        guard count > 1, bounds.width > 0 else { return }
        prepareNeighbors()
        if event.type == .swipe {
            guard !settling, abs(event.deltaX) > 0.01 else { return }
            settle(to: max(0, min(count - 1, anchor + (event.deltaX < 0 ? 1 : -1))), notify: true)
            return
        }
        // Native momentum belongs to the gesture that has already settled.
        guard event.momentumPhase.isEmpty else { return }
        let delta = abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        if !event.hasPreciseScrollingDeltas || event.phase.isEmpty {
            guard !settling, event.timestamp - lastWheelFlip > 0.3, abs(delta) > 0.1 else { return }
            lastWheelFlip = event.timestamp
            settle(to: max(0, min(count - 1, anchor + (delta < 0 ? 1 : -1))), notify: true); return
        }
        guard !settling else { return }
        if event.phase == .began || !dragging {
            dragging = true; motion = .init(); lastEvent = event.timestamp
            gestureAxisChosen = false; verticalGesture = false
            clock.start(on: window?.screen)
        }
        endTask?.cancel()
        // A touch-down event often has zero deltas. Lock the axis only after movement starts.
        if !gestureAxisChosen, max(abs(event.scrollingDeltaX), abs(event.scrollingDeltaY)) > 0.001 {
            verticalGesture = abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX)
            gestureAxisChosen = true
        }
        let axisDelta = verticalGesture ? event.scrollingDeltaY : event.scrollingDeltaX
        if abs(axisDelta) > 0.001 { motion.move(by: axisDelta, elapsed: max(0.008, event.timestamp - lastEvent), width: bounds.width, page: anchor, count: count) }
        lastEvent = event.timestamp
        if event.phase == .cancelled { settle(to: anchor, notify: false) }
        else if event.phase == .ended { finishGesture() }
        else {
            endTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
                self?.finishGesture()
            }
        }
    }
    private func finishGesture() {
        guard dragging else { return }
        settle(to: motion.destination(page: anchor, count: count, width: bounds.width, threshold: verticalGesture ? 10 : 50), notify: true)
    }
    private func settle(to target: Int, notify: Bool) {
        let start = PerfLog.enabled ? CFAbsoluteTimeGetCurrent() : 0
        prepareNeighbors()
        endTask?.cancel(); clock.stop(); dragging = false; settling = true
        animationGeneration += 1; let generation = animationGeneration
        let end = CGFloat(anchor - target) * bounds.width
        let animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = animated ? 0.22 : 0
        setTrackTranslation(end)
        if animated {
            let animation = CABasicAnimation(keyPath: "transform.translation.x")
            animation.fromValue = translation; animation.toValue = end; animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            track.layer?.add(animation, forKey: "pageSlide")
        }
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            if duration > 0 {
                do { try await Task.sleep(for: .seconds(duration)) } catch { return }
            }
            guard let self, self.animationGeneration == generation else { return }
            self.track.layer?.removeAnimation(forKey: "pageSlide")
            self.anchor = target; self.translation = 0; self.settling = false; self.motion = .init()
            self.reconcile(refresh: false)
            if PerfLog.enabled { PerfLog.since(start, "pager.settle", "from=\(self.requestedPage) to=\(target) animated=\(duration > 0)") }
            if notify { self.selection?(target) }
            else if self.requestedPage != target {
                let pending = self.requestedPage
                if abs(pending - target) == 1 { self.settle(to: pending, notify: false) }
                else { self.anchor = pending; self.reconcile(refresh: false) }
            }
        }
    }
    private func stopMotion() {
        animationGeneration += 1; endTask?.cancel(); endTask = nil; settleTask?.cancel(); settleTask = nil; clock.stop()
        dragging = false; settling = false; translation = 0; motion = .init()
        track.layer?.removeAnimation(forKey: "pageSlide"); setTrackTranslation(0)
    }
    func stop() {
        stopMotion()
        neighborTask?.cancel(); neighborTask = nil
        inputWindow?.releaseLauncherInput(owner: inputOwner); inputWindow = nil
    }
}

private final class PagingFrameClock: NSObject {
    private let step: (Double) -> Void
    private var link: CADisplayLink?
    private var previous = 0.0
    init(step: @escaping (Double) -> Void) { self.step = step }
    func start(on screen: NSScreen?) {
        guard link == nil, let screen else { return }
        previous = CACurrentMediaTime()
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        self.link = link; link.add(to: .main, forMode: .common)
    }
    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        step(max(0.001, min(0.05, now - previous))); previous = now
    }
    func stop() { link?.invalidate(); link = nil }
}
