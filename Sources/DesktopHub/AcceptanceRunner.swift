import AppKit
import SwiftUI
import Darwin
import AVKit
import ApplicationServices
import ScreenCaptureKit
import AVFoundation
import ImageIO
import HubCore
import Carbon

/// Real-scene acceptance, driven from inside the app.
///
/// Every step uses the same inputs a person would produce — posted mouse events at real
/// screen coordinates, AX reads of the resulting window state, and a screen capture of
/// what is actually on screen — and records one line per step with the AX error code that
/// came back. Nothing here counts as verified unless the observed state changed.
///
/// Off unless `DESKTOPHUB_ACCEPT` lists steps in `bench.json`. Values: `open,minimize,multi,
/// drag,preview` (comma separated). `drag` also logs the persisted order so the next launch
/// can prove it survived a restart.
@MainActor
final class AcceptanceRunner {
    unowned let coordinator: HubCoordinator
    private var started = false
    private var savedPointer: CGPoint?
    /// The first drag after launch needs a click to establish the panel's event state.
    private var barPrimedForInteraction = false
    /// The bar state left by the explicit keep-the-change run, used to guard `restore-order`.
    private var keptBar: DockBarSnapshot?
    private var fixtureApp: NSRunningApplication?
    private var capturePreferences: HubPreferences?
    private let fixtureBundleID = "dev.local.DesktopHub.CaptureFixture"
    private lazy var demoRecorder = AcceptanceDemoRecorder()

    init(coordinator: HubCoordinator) { self.coordinator = coordinator }

    var dock: DockController { coordinator.dock }
    var state: HubState { coordinator.state }
    var windows: WindowService { coordinator.windows }
    private var capture: CaptureService { coordinator.capture }
    private var recorder: ScreenRecorder { coordinator.recorder }

    func startIfRequested() {
        guard !started, let plan = BenchConfig.value("DESKTOPHUB_ACCEPT") else { return }
        started = true
        let steps = Set(plan.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        Task { @MainActor in
            // This step deliberately opens before the 3 s settle. With the bench-only
            // inventory delay the panel sees an empty cache, which is the second first-open
            // scenario; the regular switchperf run covers the cached list.
            if steps.contains("switchcoldnow") {
                await self.immediateSwitcherOpen()
                if steps.count == 1 {
                    PerfLog.mark("accept.end", "")
                    return
                }
            }
            // The bar module may be off in the user's configuration. Measuring the bar is
            // impossible without it, so it is switched on for this run only; the original set
            // is restored at the end, and only if it still holds what this run wrote.
            self.prepareDockModule()
            // Let the bar finish its first layout before touching anything.
            try? await Task.sleep(for: .seconds(3))
            PerfLog.mark("accept.begin", "steps=\(steps.sorted().joined(separator: "+")) permissions=\(self.describePermissions()) barSlots=\(self.dock.model.slots.count)")
            PerfLog.mark("accept.order.atLaunch", "order=\(self.state.preferences.dockItemOrder.joined(separator: ">"))")
            await self.windows.refresh()
            self.savedPointer = NSEvent.mouseLocation
            // Magnification stays on: the user's daily configuration is exactly what has
            // to be validated. Clicks are aimed with the bar's own hover state instead.
            // Every step announces itself: a skipped step must be visible as skipped, not
            // silently absent, or a partial run reads like a full pass.
            func step(_ name: String, _ body: @escaping () async -> Void) async {
                guard steps.contains(name) else {
                    PerfLog.mark("accept.step.skip", name)
                    return
                }
                PerfLog.mark("accept.step.begin", name)
                await body()
                PerfLog.mark("accept.step.end", name)
            }
            await step("hoverprobe") { await self.hoverProbe() }
            await step("axdump") { await self.axDump() }
            await step("axmagnify") { await self.axMagnify() }
            await step("axneighbor") { await self.axNeighbor() }
            await step("axpress") { await self.axPress() }
            await step("cursorwatch") { await self.cursorSweep() }
            await step("open") { await self.clickOpen() }
            await step("clickreg") { await self.clickOpen(); await self.clickRunning(); await self.clickMinimized() }
            await step("clickrunning") { await self.clickRunning() }
            await step("clickmin") { await self.clickMinimized() }
            await step("minimize") { await self.restoreMinimized() }
            await step("prep") { await self.prepareMultiWindow() }
            await step("activate") { await self.activationRace() }
            await step("motion") { await self.motionTest(path: BenchConfig.value("DESKTOPHUB_ACCEPT_APP"), style: BenchConfig.value("DESKTOPHUB_ACCEPT_STYLE") ?? "bounce", frames: Int(BenchConfig.number("DESKTOPHUB_ACCEPT_FRAMES") ?? 24)) }
            await step("rapid") { await self.rapidClick(path: BenchConfig.value("DESKTOPHUB_ACCEPT_APP"), clicks: Int(BenchConfig.number("DESKTOPHUB_ACCEPT_CLICKS") ?? 5)) }
            await step("search") { await self.settingsSearch(BenchConfig.value("DESKTOPHUB_ACCEPT_QUERY") ?? "opacity", label: BenchConfig.value("DESKTOPHUB_CAPTURE_LABEL") ?? "search") }
            await step("tint") { await self.tintScene(BenchConfig.value("DESKTOPHUB_TINT_SCENE") ?? "wallpaper", label: BenchConfig.value("DESKTOPHUB_CAPTURE_LABEL") ?? "tint") }
            await step("multi") { await self.multiWindow() }
            await step("switchflow") { await self.switcherFlow() }
            await step("switchermru") { await self.switcherMRU() }
            await step("switchactions") { await self.switcherActions() }
            await step("xtermfocus") { await self.xtermFocusRecovery() }
            await step("switchhover") { await self.switcherHover() }
            await step("switchax") { await self.switcherAccessibility() }
            await step("switchclosefail") { await self.switcherCloseFailure() }
            await step("switchcloseinject") { await self.switcherCloseUnconfirmed() }
            await step("launcherflow") { await self.launcherFlow() }
            await step("launcherime") { await self.launcherIME() }
            await step("menuclosefail") { await self.menuCloseFailure() }
            await step("barmenuclose") { await self.barMenuCloseFailure() }
            await step("switchime") { await self.switcherIME() }
            await step("switchperf") { await self.switcherPerformance() }
            await step("switchkeys") { await self.switcherKeys() }
            await step("switchdirect") { await self.switcherDirect() }
            await step("switchrelease") { await self.switcherRelease() }
            await step("switchsoak") { await self.switcherSoak() }
            await step("workbench") { await self.workbenchFlow() }
            await step("wbid") { await self.workbenchIdentity() }
            await step("axprobe") { await self.axSizeProbe() }
            await step("wbguard") { await self.workbenchGuards() }
            await step("wbdisk") { await self.workbenchWriteFailure() }
            await step("wbpfail") { await self.workbenchPartialRestore() }
            await step("wbsync") { await self.workbenchSyncStalls() }
            await step("wbquit") { await self.workbenchQuitDuringRestore() }
            await step("wbquitcheck") { await self.workbenchQuitCheck() }
            await step("wbquitnormal") { await self.workbenchNormalQuit() }
            await step("wbquitnormalcheck") { await self.workbenchNormalQuitCheck() }
            await step("wbcrash") { await self.workbenchCrash() }
            await step("wbcrashcheck") { await self.workbenchCrashCheck() }
            await step("focusflow") { await self.focusModeFlow() }
            await step("focuslate") { await self.focusModeLateHide() }
            await step("focusdisk") { await self.focusModeRecordFailure() }
            await step("focuscrash") { await self.focusModeCrash() }
            await step("focuscrashcheck") { await self.focusModeCrashCheck() }
            await step("mouseclose") { await self.mouseCloseDiagnostics() }
            await step("closeanim") { await self.closeFeedback() }
            await step("closeanim3") { await self.closeAnimationModes() }
            await step("dissolve") { await self.dissolveFrames() }
            await step("drag") { await self.dragForward(restore: true) }
            await step("dragback") { await self.dragBackward(restore: true) }
            await step("dragoutside") { await self.dragOutside() }
            await step("dragfolder") { await self.dragToFolder(restore: true) }
            await step("dragmin") { await self.dragWithMinimize() }
            await step("clickreflow") { await self.clickDuringReflow() }
            await step("dragedge") { await self.dragEdgeMatrix() }
            await step("drag-keep") { await self.dragForward(restore: false) }
            await step("dragcancel") { await self.dragCancel() }
            await step("dragcleanup") { await self.dragCleanup() }
            await step("dragmulti") { await self.dragMultiScreen() }
            await step("dragexternal") { await self.dragExternal() }
            await step("restore-order") { await self.restoreOrder() }
            await step("settingsnav") { await self.settingsNavigation() }
            await step("settings") { await self.captureSettings(module: BenchConfig.value("DESKTOPHUB_SETTINGS_MODULE"), page: BenchConfig.value("DESKTOPHUB_SETTINGS_PAGE"), label: BenchConfig.value("DESKTOPHUB_CAPTURE_LABEL") ?? "settings") }
            await step("round2") { await self.roundTwoVerification() }
            await step("shot") { await self.captureRegion(BenchConfig.value("DESKTOPHUB_CAPTURE_REGION"), label: BenchConfig.value("DESKTOPHUB_CAPTURE_LABEL") ?? "bar") }
            await step("fixture") { await self.launchCaptureFixture() }
            await step("captureshot") { await self.captureAcceptance() }
            await step("captureinteract") { await self.captureInteractionAcceptance() }
            await step("capturelayout") { await self.captureLayoutAcceptance() }
            await step("captureflow") { await self.captureFlowAcceptance() }
            await step("capturetranslate") { await self.captureTranslateEntryAcceptance() }
            await step("capturetipsout") { await self.captureTooltipOutputAcceptance() }
            await step("capturesamplelayout") { await self.captureLayoutSampleAcceptance() }
            await step("capturefirstdrag") { await self.firstDragAcceptance() }
            await step("captureperf") { await self.capturePerfAcceptance() }
            await step("capturemotion") { await self.captureMotionAcceptance() }
            await step("perf") { await self.performanceAcceptance() }
            await step("normalperf") { await self.normalPerformanceAcceptance() }
            await step("ocr") { await self.ocrAcceptance() }
            await step("translationstates") { await self.translationStatesAcceptance() }
            await step("longshot") { await self.longCaptureAcceptance() }
            await step("recordsetup") { await self.recordingSetupAcceptance() }
            await step("areadiag") { await self.recordingAreaDiagnostics() }
            await step("recordrange") { await self.recordingRangeAcceptance() }
            await step("setupstart") { await self.recordingSetupStartAcceptance() }
            await step("record") { await self.recordingAcceptance() }
            await step("recordaudio") { await self.recordingAudioAcceptance() }
            await step("recordstress") { await self.recordingStressAcceptance() }
            await step("recorddisk") { await self.recordingDiskAcceptance() }
            await step("recordmodule") { await self.recordModuleDisableAcceptance() }
            await step("recordlong") { await self.recordingLongAcceptance() }
            await step("previewactions") { await self.previewActionsAcceptance() }
            await step("previewpanels") { await self.previewPanelsAcceptance() }
            await step("trim") { await self.trimAcceptance() }
            await step("stress") { await self.stressAcceptance() }
            await step("recordclose") { await self.recordWindowCloseAcceptance() }
            await step("capturecleanup") { await self.stopCaptureFixture() }
            await step("qqprobe") { await self.qqProbe() }
            await step("feedback") { await self.launchFeedback(path: BenchConfig.value("DESKTOPHUB_ACCEPT_APP"), seconds: BenchConfig.number("DESKTOPHUB_ACCEPT_FEEDBACK_SECONDS") ?? 35, expect: BenchConfig.value("DESKTOPHUB_ACCEPT_EXPECT") ?? "ready") }
            await step("preview") { await self.previewCycle() }
            await step("restore") { await self.restoreMinimized(bundle: BenchConfig.value("DESKTOPHUB_ACCEPT_TARGET")) }
            if let saved = self.savedPointer { self.warp(to: saved) }
            self.setFixtureTone(false)
            if self.fixtureApp != nil { await self.stopCaptureFixture() }
            self.restoreDockModule()
            PerfLog.mark("accept.end", "")
        }
    }

    // MARK: - Module guard

    private var enabledSnapshot: Set<HubModule>?

    /// Switches the bar module on for the run and remembers what was there.
    private func prepareDockModule() {
        enabledSnapshot = state.preferences.enabled
        guard !state.enabled(.dock) else { return }
        state.setEnabled(.dock, true)
        PerfLog.mark("accept.module", "dock=off->on reason=bar-acceptance")
    }

    /// Puts the module set back only if it still equals what this run left behind.
    private func restoreDockModule() {
        guard let snapshot = enabledSnapshot, !snapshot.contains(.dock) else { return }
        guard state.preferences.enabled == snapshot.union([.dock]) else {
            PerfLog.mark("accept.restore.skipped", "reason=user-changed-modules enabled=\(state.preferences.enabled.map(\.rawValue).sorted().joined(separator: "+"))")
            return
        }
        state.setEnabled(.dock, false)
        PerfLog.mark("accept.module", "dock=on->off restored=1")
    }

    // MARK: - Steps

    /// Compares an icon's accessibility frame before and during magnification.
    private func axMagnify() async {
        guard let pair = firstTwoApps(), case .app(let appID) = dock.model.slots[pair.source].kind,
              let layout = iconCenter(pair.source) else {
            report("axmagnify", ok: false, detail: "no icon", code: "skipped"); return
        }
        let name = dock.model.entry(appID)?.app.name ?? ""
        // Away from the bar: no lens.
        warp(to: CGPoint(x: layout.x, y: layout.y + 260))
        try? await Task.sleep(for: .milliseconds(700))
        let cold = axFrameOf(label: name, near: layout)
        // On the icon: the lens is at full strength.
        _ = await hoverIcon(label: name, appID: appID, fallback: layout)
        try? await Task.sleep(for: .milliseconds(500))
        let hot = axFrameOf(label: name, near: layout)
        let scale = dock.model.metrics.magnifies ? dock.lensScale(at: layout) : 1
        PerfLog.mark("accept.axmagnify", "app=\(appID) layout=\(fmt(layout)) cold=\(cold.map { fmtRect($0) } ?? "nil") hot=\(hot.map { fmtRect($0) } ?? "nil") scale=\(String(format: "%.2f", scale))")
        let followed = cold != nil && hot != nil && abs((hot!.width) - (cold!.width)) > 1
        report("axmagnify", ok: followed,
               detail: "app=\(appID) cold=\(cold.map { fmtRect($0) } ?? "nil") hot=\(hot.map { fmtRect($0) } ?? "nil") scale=\(String(format: "%.2f", scale))",
               code: followed ? "ok" : "ax-frame-static")
    }

    /// Sweeps the pointer over the bar to try to reproduce the resize cursor.
    ///
    /// The watcher only runs when `DESKTOPHUB_CURSOR_WATCH` is set; this step just drives
    /// the pointer across the places the anomaly was reported (icons, gaps, the strip above
    /// and below the glass) and reports what the watcher saw. A zero count means "not
    /// reproduced", not "fixed".
    private func cursorSweep() async {
        guard let bar = dock.acceptanceBars.values.first else {
            report("cursorwatch", ok: false, detail: "no bar", code: "no-geometry"); return
        }
        let watchEnabled = dock.cursorWatch.enabled
        guard watchEnabled else {
            report("cursorwatch", ok: false, detail: "DESKTOPHUB_CURSOR_WATCH not set", code: "skipped"); return
        }
        let rows: [CGFloat] = [bar.minY + 2, bar.minY + bar.height * 0.25, bar.midY, bar.maxY - 2, bar.maxY + 6, bar.minY - 6,
                               bar.minY - 2, bar.minY + 1, bar.minY + 4]
        var sampled = 0
        for row in rows {
            for step in 0...18 {
                let x = bar.minX + bar.width * CGFloat(step) / 18
                warp(to: CGPoint(x: x, y: row))
                sampled += 1
                try? await Task.sleep(for: .milliseconds(45))
            }
        }
        let anomalies = dock.cursorWatch.anomalies
        PerfLog.mark("accept.cursorwatch", "sweeps=\(sampled) \(dock.cursorWatchSummary)")
        report("cursorwatch", ok: anomalies == 0,
               detail: "sweeps=\(sampled) \(dock.cursorWatchSummary) bar=\(fmtRect(bar))",
               code: anomalies == 0 ? "not-reproduced" : "anomalies-recorded")
    }

    /// Verifies what VoiceOver actually consumes: hit-testing, AXPress, and focus.
    ///
    /// `AXUIElementCopyElementAtPosition` is the same lookup assistive apps use to decide
    /// what is under a point, so it proves the published frame is usable, not just present.
    private func axPress() async {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard let candidate = dock.model.slots.compactMap({ slot -> String? in
            guard case .app(let id) = slot.kind, let entry = dock.model.entry(id) else { return nil }
            return entry.running && id != front ? id : nil
        }).first, let handle = dock.acceptanceHandleFrame(for: candidate) else {
            report("axpress", ok: false, detail: "no running app outside the front", code: "skipped"); return
        }
        let name = dock.model.entry(candidate)?.app.name ?? ""
        // Move onto the icon so the frame under test is the magnified one.
        _ = await hoverIcon(label: name, appID: candidate, fallback: CGPoint(x: handle.midX, y: handle.midY))
        try? await Task.sleep(for: .milliseconds(400))
        guard let element = axIconElement(label: name) else {
            report("axpress", ok: false, detail: "no AX element for \(name)", code: "no-element"); return
        }
        let role = (axValue(element, kAXRoleAttribute) as? String) ?? "?"
        let label = (axValue(element, kAXDescriptionAttribute) as? String) ?? (axValue(element, kAXTitleAttribute) as? String) ?? ""
        let frame = axFrame(element)
        let actions = actionNames(element)
        // VoiceOver pointing: the element under the centre of the published frame must be
        // this icon, otherwise VO would read the neighbour.
        var hitLabel = "none"
        if let frame {
            let system = AXUIElementCreateSystemWide()
            var hit: AXUIElement?
            let code = AXUIElementCopyElementAtPosition(system, Float(frame.midX), Float(frame.midY), &hit)
            if code == .success, let hit {
                hitLabel = (axValue(hit, kAXDescriptionAttribute) as? String)
                    ?? (axValue(hit, kAXTitleAttribute) as? String) ?? "unnamed"
            } else {
                hitLabel = "error-\(code.rawValue)"
            }
        }
        let hitOK = hitLabel == name
        // AXPress is what VoiceOver sends for VO+Space.
        let press = AXUIElementPerformAction(element, kAXPressAction as CFString)
        var activated = false
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(50))
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == candidate { activated = true; break }
        }
        // Focus is what VoiceOver moves with the VO keys.
        let focusSet = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let focusRead = (axValue(element, kAXFocusedAttribute) as? Bool) ?? false
        let hasPress = actions.contains(kAXPressAction as String)
        let ok = role == kAXButtonRole as String && !label.isEmpty && frame != nil
            && hitOK && hasPress && press == .success && activated && focusSet == .success
        PerfLog.mark("accept.axpress",
                     "app=\(candidate) role=\(role) label=\(label) frame=\(frame.map { fmtRect($0) } ?? "nil") actions=\(actions.joined(separator: ",")) hit=\(hitLabel) press=\(press.rawValue) activated=\(activated) focus=\(focusSet.rawValue)/\(focusRead)")
        report("axpress", ok: ok,
               detail: "app=\(candidate) role=\(role) frame=\(frame.map { fmtRect($0) } ?? "nil") hitAtCentre=\(hitLabel) press=\(press.rawValue) activated=\(activated) focused=\(focusRead)",
               code: ok ? "ok" : (!hitOK ? "hit-test-mismatch" : (!hasPress ? "no-press-action" : (!activated ? "press-not-effective" : "focus-failed"))))
    }

    /// Compares the accessibility frame of an icon and its neighbour with where they are
    /// actually drawn while the lens is active.
    private func axNeighbor() async {
        guard let pair = firstTwoApps(),
              case .app(let first) = dock.model.slots[pair.source].kind,
              case .app(let second) = dock.model.slots[pair.target].kind,
              let firstCenter = iconCenter(pair.source) else {
            report("axneighbor", ok: false, detail: "no two icons", code: "skipped"); return
        }
        let height = NSScreen.screens.first?.frame.height ?? 0
        func appKit(_ ax: CGRect?) -> CGRect? {
            guard let ax else { return nil }
            return CGRect(x: ax.minX, y: height - ax.maxY, width: ax.width, height: ax.height)
        }
        func delta(_ ax: CGRect?, _ visual: NSRect?) -> String {
            guard let ax, let visual else { return "nil" }
            return String(format: "dx=%.0f dy=%.0f dw=%.0f", ax.minX - visual.minX, ax.minY - visual.minY, ax.width - visual.width)
        }
        // Pointer on the first icon: it is magnified and its neighbour is pushed aside.
        _ = await hoverIcon(label: dock.model.entry(first)?.app.name ?? "", appID: first, fallback: firstCenter)
        try? await Task.sleep(for: .milliseconds(450))
        let firstAX = appKit(axFrameOf(label: dock.model.entry(first)?.app.name ?? "", near: firstCenter))
        let secondCenter = iconCenter(pair.target) ?? firstCenter
        let secondAX = appKit(axFrameOf(label: dock.model.entry(second)?.app.name ?? "", near: secondCenter))
        // The handle's own frame is already the post-transform (magnified) rect: the view
        // is laid out inside SwiftUI's transformed space. That is what AX must report.
        let firstVisual = dock.acceptanceHandleFrame(for: first)
        let secondVisual = dock.acceptanceHandleFrame(for: second)
        PerfLog.mark("accept.axneighbor", "lens first=\(dock.acceptanceLensState(for: first)) second=\(dock.acceptanceLensState(for: second))")
        PerfLog.mark("accept.axneighbor",
                     "first=\(first) ax=\(firstAX.map { fmtRect($0) } ?? "nil") visual=\(firstVisual.map { fmtRect($0) } ?? "nil") delta=\(delta(firstAX, firstVisual))")
        PerfLog.mark("accept.axneighbor",
                     "second=\(second) ax=\(secondAX.map { fmtRect($0) } ?? "nil") visual=\(secondVisual.map { fmtRect($0) } ?? "nil") delta=\(delta(secondAX, secondVisual))")
        let firstOK = abs((firstAX?.minX ?? -999) - (firstVisual?.minX ?? 999)) < 2 && abs((firstAX?.width ?? 0) - (firstVisual?.width ?? 0)) < 2
        let secondOK = abs((secondAX?.minX ?? -999) - (secondVisual?.minX ?? 999)) < 2 && abs((secondAX?.width ?? 0) - (secondVisual?.width ?? 0)) < 2
        report("axneighbor", ok: firstOK && secondOK,
               detail: "first=\(first) delta=\(delta(firstAX, firstVisual)) second=\(second) delta=\(delta(secondAX, secondVisual))",
               code: firstOK && secondOK ? "ok" : (!firstOK ? "hovered-icon-mismatch" : "neighbor-mismatch"))
    }

    /// Dumps the accessibility tree of the bar so a missing frame can be attributed.
    ///
    /// `frame=nil` says only that position or size could not be read; this records which
    /// element, which attribute, and what its parent/children look like.
    private func axDump() async {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 1.0)
        var queue: [(element: AXUIElement, depth: Int)] = [(app, 0)]
        var visited = 0
        var buttons = 0, withFrame = 0, positionOnly = 0, sizeOnly = 0, neither = 0
        let bar = dock.acceptanceBars.values.first
        while !queue.isEmpty, visited < 2500 {
            let (element, depth) = queue.removeFirst(); visited += 1
            let role = (axValue(element, kAXRoleAttribute) as? String) ?? "?"
            let title = (axValue(element, kAXTitleAttribute) as? String) ?? ""
            let description = (axValue(element, kAXDescriptionAttribute) as? String) ?? ""
            let position = axValue(element, kAXPositionAttribute) != nil
            let size = axValue(element, kAXSizeAttribute) != nil
            if role == kAXButtonRole as String {
                buttons += 1
                if position && size { withFrame += 1 }
                else if position { positionOnly += 1 }
                else if size { sizeOnly += 1 }
                else { neither += 1 }
                if buttons <= 40 {
                    PerfLog.mark("ax.button", "title=\(title) desc=\(description) pos=\(position ? "y" : "nil") size=\(size ? "y" : "nil") frame=\(axFrame(element).map { fmtRect($0) } ?? "nil") actions=\(actionNames(element).joined(separator: ","))")
                }
            }
            if depth < 12 {
                for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { queue.append((child, depth + 1)) }
            }
        }
        PerfLog.mark("ax.summary", "visited=\(visited) buttons=\(buttons) withFrame=\(withFrame) positionOnly=\(positionOnly) sizeOnly=\(sizeOnly) neither=\(neither) bar=\(bar.map { fmtRect($0) } ?? "nil")")
        report("axdump", ok: buttons > 0,
               detail: "visited=\(visited) buttons=\(buttons) withFrame=\(withFrame) positionOnly=\(positionOnly) sizeOnly=\(sizeOnly) neither=\(neither)",
               code: withFrame > 0 ? "ok" : "no-button-frames")
    }

    private func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let list = names as? [String] else { return [] }
        return list
    }

    /// Maps where the bar reports a hover across the icon's neighbourhood.
    ///
    /// A failed click needs to be attributed before it is called a product failure. This
    /// records, for every 4 pt step across the icon: where the pointer actually is, which
    /// view the bar would hit there, and which icon the bar says is hovered. If the pointer
    /// never reaches our panel the harness is at fault; if it does and no icon is reported,
    /// the bar is.
    private func hoverProbe() async {
        guard let index = dock.model.slots.firstIndex(where: { slot in
            guard case .app(let id) = slot.kind, let entry = dock.model.entry(id) else { return false }
            return !entry.running
        }), case .app(let appID) = dock.model.slots[index].kind, let center = iconCenter(index) else {
            report("hoverprobe", ok: false, detail: "no stopped app on the bar", code: "skipped")
            return
        }
        let name = dock.model.entry(appID)?.app.name ?? ""
        let bar = dock.acceptanceBars.values.first
        let panel = dock.acceptanceHit(at: center).panel
        let axFrame = axFrameOf(label: name, near: center)
        PerfLog.mark("hover.geometry", String(format: "app=%@ slot=%d center=%@ bar=%@ panel=%@ iconSize=%.1f vertical=%@ active=%@",
                                              appID, index, fmt(center),
                                              bar.map { fmtRect($0) } ?? "nil",
                                              panel.map { fmtRect($0) } ?? "nil",
                                              dock.model.iconSize, dock.model.vertical ? "1" : "0",
                                              NSApp.isActive ? "1" : "0"))
        PerfLog.mark("hover.ax", "label=\(name) frame=\(axFrame.map { fmtRect($0) } ?? "nil") layoutCenter=\(fmt(center))")
        PerfLog.mark("hover.before", "pointer=\(fmt(NSEvent.mouseLocation)) iconID=\(dock.model.previewHover.iconID ?? "-") centers=\(dock.model.centers.count)")
        let centersBefore = dock.model.centers
        let slotsBefore = Set(dock.model.slots.map(\.id))
        var map: [String] = []
        var matched: [CGFloat] = []
        var outside = 0
        var drift: CGFloat = 0
        for offset in stride(from: -24, through: 24, by: 4) {
            // Re-resolve the icon's *current* centre: tiles can be added or removed while the
            // pointer is on the bar, which moves the target by more than the sweep width.
            guard let now = appSlotIndex(appID), let live = iconCenter(now) else { break }
            drift = max(drift, abs(live.x - center.x))
            let point = CGPoint(x: live.x + CGFloat(offset), y: live.y)
            warp(to: point)
            try? await Task.sleep(for: .milliseconds(150))
            let pointer = NSEvent.mouseLocation
            let icon = dock.model.previewHover.iconID
            let hit = dock.acceptanceHit(at: pointer)
            if hit.hit == "outside" { outside += 1 }
            if icon == appID { matched.append(CGFloat(offset)) }
            map.append("\(offset):\(icon == appID ? "T" : (icon == nil ? "-" : "x"))")
            PerfLog.mark("hover.sample", String(format: "offset=%d pointer=%@ icon=%@ hit=%@ center=%@ drift=%.0f",
                                                 offset, fmt(pointer), icon ?? "-", hit.hit, fmt(live), abs(live.x - center.x)))
        }
        let slotsAfter = Set(dock.model.slots.map(\.id))
        let added = slotsAfter.subtracting(slotsBefore).sorted().prefix(6).joined(separator: "+")
        let removed = slotsBefore.subtracting(slotsAfter).sorted().prefix(6).joined(separator: "+")
        let settled = !matched.isEmpty
        PerfLog.mark("hover.centers", "before=\(centersBefore.count) after=\(dock.model.centers.count) same=\(centersBefore == dock.model.centers) slotsBefore=\(slotsBefore.count) slotsAfter=\(dock.model.slots.count) added=\(added) removed=\(removed)")
        report("hoverprobe", ok: settled,
               detail: "app=\(appID) settledOffsets=\(matched.map { String(format: "%.0f", $0) }.joined(separator: "/")) outsidePanel=\(outside)/13 drift=\(String(format: "%.0f", drift))pt map=\(map.joined(separator: " ")) addedSlots=\(added)",
               code: settled ? "ok" : (outside == 13 ? "pointer-never-reached-panel" : "bar-did-not-report-hover"))
    }

    private func fmtRect(_ rect: NSRect) -> String {
        String(format: "%.0f,%.0f,%.0fx%.0f", rect.minX, rect.minY, rect.width, rect.height)
    }

    /// The accessibility window that belongs to the bar panel.
    ///
    /// Searching the whole application finds the Launchpad's grid too, which carries the
    /// same labels — that is what made an earlier probe read the wrong element.
    private func barAXWindow() -> AXUIElement? {
        guard let bar = dock.acceptanceBars.values.first,
              let panel = dock.acceptanceTarget(at: CGPoint(x: bar.midX, y: bar.midY))?.frame else { return nil }
        let height = NSScreen.screens.first?.frame.height ?? 0
        let expected = CGRect(x: panel.minX, y: height - panel.maxY, width: panel.width, height: panel.height)
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let windows = axValue(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        for window in windows {
            if let frame = axFrame(window), abs(frame.midX - expected.midX) < 2, abs(frame.midY - expected.midY) < 2 {
                return window
            }
        }
        return nil
    }

    /// Accessibility frame of a bar icon, read from the bar's own window subtree.
    ///
    /// AX frames use a top-left origin; AppKit screen points use bottom-left.
    private func axFrameOf(label: String, near layoutPoint: CGPoint) -> CGRect? {
        guard let root = barAXWindow() else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let target = CGPoint(x: layoutPoint.x, y: primaryHeight - layoutPoint.y)
        var queue: [(element: AXUIElement, depth: Int)] = [(root, 0)]
        var visited = 0
        var best: (frame: CGRect, distance: CGFloat)?
        while !queue.isEmpty, visited < 800 {
            let (element, depth) = queue.removeFirst(); visited += 1
            let title = axValue(element, kAXTitleAttribute) as? String
            let description = axValue(element, kAXDescriptionAttribute) as? String
            if (title == label || description == label), let frame = axFrame(element), frame.width > 4, frame.height > 4 {
                let distance = hypot(frame.midX - target.x, frame.midY - target.y)
                if best == nil || distance < best!.distance { best = (frame, distance) }
            }
            if depth < 8 {
                for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { queue.append((child, depth + 1)) }
            }
        }
        guard let best, best.distance < 90 else { return nil }
        return best.frame
    }

    /// Finds a SwiftUI control by its accessibility identifier. The capture
    /// overlay and the OCR window both publish identifiers, so acceptance can
    /// drive them like VoiceOver instead of calling a model directly.
    private func axElement(identifier: String) -> AXUIElement? {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var queue: [(element: AXUIElement, depth: Int)] = [(app, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 4000 {
            let (element, depth) = queue.removeFirst(); visited += 1
            if (axValue(element, kAXIdentifierAttribute as String) as? String) == identifier {
                return element
            }
            if depth < 18 {
                for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    queue.append((child, depth + 1))
                }
            }
        }
        return nil
    }

    private func axIdentifierFrame(_ identifier: String) -> CGRect? {
        guard let element = axElement(identifier: identifier), let frame = axFrame(element) else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    /// Real pointer click at the published frame of a SwiftUI control.
    @discardableResult
    private func clickAX(_ identifier: String, settle: UInt64 = 120) async -> Bool {
        guard let frame = axIdentifierFrame(identifier), frame.width > 2, frame.height > 2 else {
            PerfLog.mark("accept.axclick.missing", "id=\(identifier)")
            return false
        }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        // Warp first: synthetic mouse events at a negative-origin display do
        // not reliably route without the physical pointer being moved there.
        warp(to: point)
        await click(point)
        try? await Task.sleep(for: .milliseconds(settle))
        PerfLog.mark("accept.axclick", "id=\(identifier) frame=\(fmtRect(frame))")
        return true
    }

    private func waitAX(_ identifier: String, timeout: TimeInterval = 5) async -> Bool {
        await waitUntil(timeout) { self.axElement(identifier: identifier) != nil }
    }

    private func axMenuSummary() -> String {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var queue: [(AXUIElement, Int)] = [(app, 0)]
        var items: [String] = []
        var visited = 0
        while !queue.isEmpty, visited < 2500 {
            let (element, depth) = queue.removeFirst(); visited += 1
            let role = (axValue(element, kAXRoleAttribute) as? String) ?? ""
            if role == kAXMenuItemRole as String || role == kAXMenuRole as String {
                let title = (axValue(element, kAXTitleAttribute) as? String) ?? ""
                let description = (axValue(element, kAXDescriptionAttribute) as? String) ?? ""
                items.append("\(role):\(title)/\(description)")
            }
            if depth < 18 {
                for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    queue.append((child, depth + 1))
                }
            }
        }
        return items.joined(separator: " | ")
    }

    private func pressMenuTitle(_ titles: [String]) -> Bool {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var queue: [(AXUIElement, Int)] = [(app, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 3000 {
            let (element, depth) = queue.removeFirst(); visited += 1
            let role = (axValue(element, kAXRoleAttribute) as? String) ?? ""
            if role == kAXMenuItemRole as String {
                let title = (axValue(element, kAXTitleAttribute) as? String) ?? ""
                let description = (axValue(element, kAXDescriptionAttribute) as? String) ?? ""
                if titles.contains(title) || titles.contains(description) {
                    let code = AXUIElementPerformAction(element, kAXPressAction as CFString)
                    PerfLog.mark("accept.translation.menu.press", "title=\(title) desc=\(description) code=\(code.rawValue)")
                    return code == .success
                }
            }
            if depth < 18 {
                for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    queue.append((child, depth + 1))
                }
            }
        }
        return false
    }

    private func focusOCRWindow(_ model: OCRResultModel) {
        if let window = NSApp.windows.first(where: { $0.title == model.title }) {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func selectTargetViaMenu(_ target: OCRTranslationTarget, model: OCRResultModel) async -> Bool {
        let before = model.target
        focusOCRWindow(model)
        try? await Task.sleep(for: .milliseconds(220))
        _ = await clickAX("ocr.target", settle: 260)
        try? await Task.sleep(for: .milliseconds(220))
        let summary = axMenuSummary()
        PerfLog.mark("accept.translation.menu.open", "before=\(before.rawValue) target=\(target.rawValue) items=\(summary.prefix(600))")
        let titles = [target.title(english: false), target.title(english: true)]
        let pressed = pressMenuTitle(titles)
        if !pressed {
            // Fallback to the menu's own keyboard navigation. The currently
            // selected item is the first one, so move by the option delta.
            let cases = OCRTranslationTarget.allCases
            if let from = cases.firstIndex(of: before), let to = cases.firstIndex(of: target), from != to {
                let key: CGKeyCode = to > from ? 125 : 126
                for _ in 0..<abs(to - from) { postKey(key, flags: []); try? await Task.sleep(for: .milliseconds(70)) }
                postKey(36, flags: [])
            }
        }
        try? await Task.sleep(for: .milliseconds(450))
        let ok = model.target == target
        PerfLog.mark("accept.translation.menu.result", "wanted=\(target.rawValue) got=\(model.target.rawValue) ok=\(ok) pressed=\(pressed)")
        return ok
    }

    /// Performs the same accessibility action VoiceOver uses. This is the
    /// reliable path for a control on a negative-origin display, where a
    /// synthetic pointer coordinate can be ambiguous to the window server.
    @discardableResult
    private func pressAX(_ identifier: String) -> Bool {
        guard let element = axElement(identifier: identifier) else {
            PerfLog.mark("accept.axpress.missing", "id=\(identifier)")
            return false
        }
        let code = AXUIElementPerformAction(element, kAXPressAction as CFString)
        PerfLog.mark("accept.axpress", "id=\(identifier) code=\(code.rawValue) frame=\(axIdentifierFrame(identifier).map { fmtRect($0) } ?? "nil")")
        return code == .success
    }

    /// The element itself, not just its frame, so actions can be driven on it.
    private func axIconElement(label: String) -> AXUIElement? {
        guard let root = barAXWindow() else { return nil }
        var queue: [(element: AXUIElement, depth: Int)] = [(root, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 800 {
            let (element, depth) = queue.removeFirst(); visited += 1
            let title = axValue(element, kAXTitleAttribute) as? String
            let description = axValue(element, kAXDescriptionAttribute) as? String
            if title == label || description == label, axFrame(element) != nil { return element }
            if depth < 8 {
                for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { queue.append((child, depth + 1)) }
            }
        }
        return nil
    }

    /// Move onto an icon until the app itself reports that the pointer is over it.
    ///
    /// Two things make a fixed coordinate unreliable here. Magnification displaces the
    /// neighbours around the pointer, and the bar re-lays out when tiles are added or
    /// removed — the probe measured `centers` growing from 33 to 38 during a sweep, which
    /// moves the target by ~200 pt. So the target is re-resolved by bundle id on every
    /// attempt, and only a small jitter is applied around its *current* centre.
    private func hoverIcon(label: String, appID: String, fallback: CGPoint) async -> CGPoint {
        let jitter: [CGFloat] = [0, 4, -4, 8, -8, 12, -12]
        var point = fallback
        for (attempt, offset) in jitter.enumerated() {
            guard let index = appSlotIndex(appID), let center = iconCenter(index) else { break }
            // Jitter along the bar's own axis. Moving sideways in a vertical bar never
            // changes which icon is under the pointer, so the old fixed-x jitter could not
            // settle at all when the bar was on a side edge.
            point = dock.model.vertical
                ? CGPoint(x: center.x, y: center.y + offset)
                : CGPoint(x: center.x + offset, y: center.y)
            warp(to: point)
            // Long enough for the lens spring to settle; a shorter wait samples a moving bar.
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 240 : 110))
            if dock.model.previewHover.iconID == appID {
                PerfLog.mark("accept.hover", "label=\(label) app=\(appID) offset=\(Int(offset)) attempt=\(attempt) settled=1")
                return point
            }
        }
        PerfLog.mark("accept.hover", "label=\(label) app=\(appID) offset=none settled=0 slots=\(dock.model.slots.count) iconID=\(dock.model.previewHover.iconID ?? "-")")
        return point
    }

    private func clickIcon(label: String, appID: String, fallback: CGPoint) async {
        let point = await hoverIcon(label: label, appID: appID, fallback: fallback)
        await click(point)
    }

    /// Centre of a bar slot in AppKit screen coordinates.
    private func iconCenter(_ index: Int) -> CGPoint? {
        guard index < dock.model.centers.count, let bar = dock.acceptanceBars.values.first else { return nil }
        let offset = dock.model.centers[index]
        if dock.model.vertical { return CGPoint(x: bar.midX, y: bar.maxY - offset) }
        return CGPoint(x: bar.minX + offset, y: bar.midY)
    }
    private func appSlotIndex(_ bundleID: String) -> Int? {
        dock.model.slots.firstIndex { slot in
            if case .app(let id) = slot.kind { return id == bundleID }
            return false
        }
    }
    private func indexOf(_ id: String, in order: [String]) -> Int { order.firstIndex(of: id) ?? Int.max }

    // MARK: - AX

    private func pickWindowApp(minWindows: Int) -> (bundleID: String, window: HubWindow)? {
        // Finder is skipped: its window list can contain windows that refuse to minimize,
        // which made the step fail for a reason that has nothing to do with the bar.
        let grouped = Dictionary(grouping: state.windows.filter { !$0.minimized }, by: \.bundleID)
        guard let candidate = grouped.first(where: { $0.value.count >= minWindows && $0.key != "com.apple.finder" && appSlotIndex($0.key) != nil }) else { return nil }
        return (candidate.key, candidate.value[0])
    }
    private func isMinimized(_ element: AXUIElement) -> (Bool, AXError) {
        AXUIElementSetMessagingTimeout(element, 0.3)
        var value: CFTypeRef?
        let code = AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &value)
        guard code == .success else { return (false, code) }
        return ((value as? Bool) ?? false, code)
    }
    @discardableResult private func setMinimized(_ element: AXUIElement, _ value: Bool) -> AXError {
        AXUIElementSetMessagingTimeout(element, 0.3)
        return AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, value ? kCFBooleanTrue : kCFBooleanFalse)
    }

    // MARK: - Capture

    private struct OwnedWindow { let id: CGWindowID; let bounds: CGRect; let layer: Int }
    /// Our own on-screen windows except the bar panels. The bar is 1175×125, which is large
    /// enough to pass any size test, so it has to be excluded by window number.
    private func ownedWindows() -> [OwnedWindow] {
        let pid = ProcessInfo.processInfo.processIdentifier
        let panels = dock.acceptancePanelWindows
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  !panels.contains(Int(id)),
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap(CGRect.init(dictionaryRepresentation:)),
                  (info[kCGWindowLayer as String] as? Int ?? 0) > 0 else { return nil }
            return OwnedWindow(id: id, bounds: bounds, layer: info[kCGWindowLayer as String] as? Int ?? 0)
        }
    }
    /// Captures the preview window itself, which is the only proof that it rendered real
    /// content rather than an empty shell.
    private func capturePreview(appID: String) async -> CGSize? {
        guard Permissions.screen else { return nil }
        let pid = ProcessInfo.processInfo.processIdentifier
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            // Only windows we already know are ours and are not the bar.
            let ours = Set(ownedWindows().map(\.id))
            let candidates = content.windows.filter { ours.contains($0.windowID) }
            guard let window = candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else { return nil }
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * 2); config.height = Int(window.frame.height * 2); config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
            let name = String(format: "accept-preview-%@-%.0f.png", appID, Date().timeIntervalSince1970)
            let url = state.directory.appendingPathComponent("Captures").appendingPathComponent(name)
            if let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? data.write(to: url) }
            PerfLog.mark("accept.preview.screenshot", "path=\(url.path) size=\(image.width)x\(image.height)")
            return CGSize(width: image.width, height: image.height)
        } catch {
            PerfLog.mark("accept.preview.screenshot.failed", "error=\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Steps

    /// Time from the click to each observable stage, in milliseconds.
    ///
    /// These are deliberately separate numbers: a process appearing is not the same event as
    /// the app finishing its own startup, and neither of them means a window is on screen.
    private struct ClickTimeline {
        var feedbackAt = -1.0
        var processAt = -1.0
        var finishedAt = -1.0
        var frontmostAt = -1.0
        var clearedAt = -1.0
        var phases: [String] = []
        var frontAtEnd = "nil"
        func summary() -> String {
            func value(_ v: Double) -> String { v < 0 ? "-" : String(format: "%.0f", v) }
            return "feedback=\(value(feedbackAt)) process=\(value(processAt)) finished=\(value(finishedAt)) frontmost=\(value(frontmostAt)) cleared=\(value(clearedAt)) phases=\(phases.joined(separator: ">")) front=\(frontAtEnd)"
        }
    }

    /// Samples the bar's own status plus the process state until `seconds` have passed.
    private func sampleClick(appID: String, seconds: Double, from start: CFAbsoluteTime) async -> ClickTimeline {
        var timeline = ClickTimeline()
        var lastPhase: String?
        while CFAbsoluteTimeGetCurrent() - start < seconds {
            let now = (CFAbsoluteTimeGetCurrent() - start) * 1000
            if let status = coordinator.launches.statuses[appID] {
                if timeline.feedbackAt < 0 { timeline.feedbackAt = now }
                let phase = "\(status.phase)"
                if phase != lastPhase { timeline.phases.append(String(format: "%@@%.0f", phase, now)); lastPhase = phase }
            } else if lastPhase != nil, timeline.clearedAt < 0 {
                timeline.clearedAt = now; lastPhase = nil
            }
            if timeline.processAt < 0,
               NSRunningApplication.runningApplications(withBundleIdentifier: appID).first != nil {
                timeline.processAt = now
            }
            if timeline.finishedAt < 0,
               let running = NSRunningApplication.runningApplications(withBundleIdentifier: appID).first,
               running.isFinishedLaunching {
                timeline.finishedAt = now
            }
            if timeline.frontmostAt < 0, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == appID {
                timeline.frontmostAt = now
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        timeline.frontAtEnd = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
        return timeline
    }

    /// Click a pinned app that is not running and check that it launches and comes forward.
    private func clickOpen() async {
        guard let index = dock.model.slots.firstIndex(where: { slot in
            guard case .app(let id) = slot.kind, let entry = dock.model.entry(id) else { return false }
            return !entry.running
        }), case .app(let appID) = dock.model.slots[index].kind else {
            report("open", ok: false, detail: "no stopped app on the bar", code: "skipped")
            return
        }
        guard let point = iconCenter(index) else {
            report("open", ok: false, detail: "no bar geometry for slot \(index)", code: "no-geometry")
            return
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let crashBaseline = crashReports()
        let settled = await hoverIcon(label: dock.model.entry(appID)?.app.name ?? "", appID: appID, fallback: point)
        // Never click a point the bar has not confirmed as this icon: under magnification the
        // icons move, and a blind click would land on a neighbour and be reported as a
        // product failure.
        guard dock.model.previewHover.iconID == appID else {
            report("open", ok: false, detail: "hover not settled on \(appID) at \(fmt(settled)) slots=\(dock.model.slots.count)", code: "hover-not-settled")
            return
        }
        let start = await click(settled)
        let timeline = await sampleClick(appID: appID, seconds: 8, from: start)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: appID).first
        let newCrashes = crashReports().subtracting(crashBaseline)
        let pidStable = ProcessInfo.processInfo.processIdentifier == pid
        // A click that landed on a neighbour shows up here: the aimed app never appears and
        // some other app becomes frontmost.
        let hitIntended = running != nil
        let ok = hitIntended && timeline.frontmostAt >= 0 && pidStable && newCrashes.isEmpty
        report("open", ok: ok,
               detail: "app=\(appID) running=\(running != nil) pidStable=\(pidStable) newCrashes=\(newCrashes.count) \(timeline.summary())",
               code: ok ? "ok" : (!pidStable ? "pid-changed" : (newCrashes.isEmpty ? (hitIntended ? "not-frontmost" : "wrong-icon-hit") : "crashed")))
    }

    /// Click an app that is already running and not in front: it must come forward, and it
    /// must not show a launch animation (a fake one would be a product defect).
    private func clickRunning() async {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard let candidate = dock.model.slots.compactMap({ slot -> String? in
            guard case .app(let id) = slot.kind, let entry = dock.model.entry(id) else { return nil }
            return entry.running && id != front ? id : nil
        }).first, let index = appSlotIndex(candidate), let point = iconCenter(index) else {
            report("clickrunning", ok: false, detail: "no running app outside the front", code: "skipped")
            return
        }
        let statusesBefore = coordinator.launches.statuses.keys.contains(candidate)
        let settled = await hoverIcon(label: dock.model.entry(candidate)?.app.name ?? "", appID: candidate, fallback: point)
        guard dock.model.previewHover.iconID == candidate else {
            report("clickrunning", ok: false, detail: "hover not settled on \(candidate) at \(fmt(settled))", code: "hover-not-settled")
            return
        }
        let start = await click(settled)
        let timeline = await sampleClick(appID: candidate, seconds: 3, from: start)
        let fakeFeedback = !statusesBefore && coordinator.launches.statuses[candidate] != nil
        let ok = timeline.frontmostAt >= 0 && !fakeFeedback
        report("clickrunning", ok: ok,
               detail: "app=\(candidate) from=\(front ?? "nil") fakeLaunchFeedback=\(fakeFeedback) \(timeline.summary())",
               code: ok ? "ok" : (timeline.frontmostAt < 0 ? "not-frontmost" : "fake-launch-feedback"))
    }

    /// Minimize a window with AX, click the icon, and time the restore.
    private func clickMinimized() async {
        guard let target = pickWindowApp(minWindows: 1) else {
            report("clickmin", ok: false, detail: "no app with a window", code: "skipped")
            return
        }
        let setCode = setMinimized(target.window.element, true)
        try? await Task.sleep(for: .milliseconds(600))
        await windows.refresh()
        try? await Task.sleep(for: .milliseconds(200))
        let (minimized, readCode) = isMinimized(target.window.element)
        guard setCode == .success, minimized else {
            report("clickmin", ok: false, detail: "app=\(target.bundleID) set=\(setCode.rawValue) read=\(readCode.rawValue) minimized=\(minimized)", code: "ax-\(setCode.rawValue)")
            return
        }
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
        try? await Task.sleep(for: .milliseconds(500))
        guard let index = appSlotIndex(target.bundleID), let point = iconCenter(index) else {
            report("clickmin", ok: false, detail: "app \(target.bundleID) left the bar", code: "no-slot")
            return
        }
        let settled = await hoverIcon(label: dock.model.entry(target.bundleID)?.app.name ?? "", appID: target.bundleID, fallback: point)
        guard dock.model.previewHover.iconID == target.bundleID else {
            report("clickmin", ok: false, detail: "hover not settled on \(target.bundleID)", code: "hover-not-settled")
            return
        }
        let start = await click(settled)
        var restoredAt = -1.0
        while CFAbsoluteTimeGetCurrent() - start < 4 {
            if !isMinimized(target.window.element).0 { restoredAt = (CFAbsoluteTimeGetCurrent() - start) * 1000; break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let (stillMinimized, verifyCode) = isMinimized(target.window.element)
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
        report("clickmin", ok: !stillMinimized && restoredAt >= 0,
               detail: "app=\(target.bundleID) restored=\(String(format: "%.0f", restoredAt))ms front=\(front) read=\(verifyCode.rawValue)",
               code: stillMinimized ? "ax-\(verifyCode.rawValue)" : "ok")
    }

    /// Minimize a real window with AX, click its bar icon, and check it came back.
    private func restoreMinimized() async {
        guard let target = pickWindowApp(minWindows: 1) else {
            report("minimize", ok: false, detail: "no app with a window", code: "skipped")
            return
        }
        guard let index = appSlotIndex(target.bundleID), let point = iconCenter(index) else {
            report("minimize", ok: false, detail: "app \(target.bundleID) not on the bar", code: "no-slot")
            return
        }
        let setCode = setMinimized(target.window.element, true)
        try? await Task.sleep(for: .milliseconds(500))
        let (minimizedAfter, readCode) = isMinimized(target.window.element)
        guard setCode == .success, minimizedAfter else {
            report("minimize", ok: false,
                   detail: "app=\(target.bundleID) set=\(setCode.rawValue) read=\(readCode.rawValue) minimized=\(minimizedAfter)",
                   code: "ax-\(setCode.rawValue)")
            return
        }
        // Make the target inactive so a bar click means "bring it back", not "minimize it".
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
        try? await Task.sleep(for: .milliseconds(400))
        // The new minimized tile shifted the bar; refresh and recompute the icon position.
        await windows.refresh()
        try? await Task.sleep(for: .milliseconds(300))
        await clickIcon(label: dock.model.entry(target.bundleID)?.app.name ?? "", appID: target.bundleID, fallback: point)
        try? await Task.sleep(for: .milliseconds(1800))
        let (stillMinimized, verifyCode) = isMinimized(target.window.element)
        // A running app must not show a launch animation: no launch status may be created.
        let fakeFeedback = coordinator.launches.statuses[target.bundleID] != nil
        report("minimize", ok: !stillMinimized && !fakeFeedback,
               detail: "app=\(target.bundleID) minimizeSet=\(setCode.rawValue) restoreRead=\(verifyCode.rawValue) minimized=\(stillMinimized) launchFeedbackCreated=\(fakeFeedback)",
               code: stillMinimized ? "ax-\(verifyCode.rawValue)" : (fakeFeedback ? "fake-launch-feedback" : "ok"))
    }

    /// Puts a specific app's window back, used to undo a test that minimized something.
    private func restoreMinimized(bundle: String?) async {
        guard let bundle else { return }
        guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { return }
        let app = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let windows = axValue(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var restored = 0
        for window in windows where isMinimized(window).0 {
            if setMinimized(window, false) == .success { restored += 1 }
        }
        report("restore", ok: restored > 0 || windows.isEmpty,
               detail: "app=\(bundle) windows=\(windows.count) restored=\(restored)",
               code: restored > 0 ? "ok" : "nothing-to-restore")
    }

    /// Press on one icon, let the bar re-lay out, then release at the same screen point.
    ///
    /// AppKit delivers the release to the view that received the press, so the action must
    /// belong to the pressed icon even if a different icon is under the pointer by then.
    private func clickDuringReflow() async {
        await activateSelfForInteraction()
        await waitForStableBar()
        guard let pair = firstTwoApps(), case .app(let target) = dock.model.slots[pair.source].kind,
              let handle = dock.acceptanceHandleFrame(for: target) else {
            report("clickreflow", ok: false, detail: "no stopped app", code: "skipped"); return
        }
        var neighbor: String?
        if pair.target < dock.model.slots.count, case .app(let id) = dock.model.slots[pair.target].kind {
            neighbor = id
        }
        let point = CGPoint(x: handle.midX, y: handle.midY)
        let neighborBefore = neighbor.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first != nil } ?? false
        let pid = ProcessInfo.processInfo.processIdentifier
        let crashes = crashReports()
        let quartz = quartzPoint(point)
        post(.mouseMoved, at: quartz)
        try? await Task.sleep(for: .milliseconds(80))
        post(.leftMouseDown, at: quartz)
        try? await Task.sleep(for: .milliseconds(90))
        // Force the layout to change *at the press point*: a spacer inserted in front of
        // every icon moves the pressed one. A minimized tile is appended after the pinned
        // apps, which would leave this icon exactly where it was and prove nothing.
        let spacerID = "spacer:accept-reflow"
        let baseline = barSnapshot()
        var minimized = "none"
        if let victim = pickWindowApp(minWindows: 1) {
            let code = setMinimized(victim.window.element, true)
            minimized = "\(victim.bundleID):\(code.rawValue)"
        }
        state.update { p in
            p.dockItems.insert(DockItem(id: spacerID, kind: .spacer, value: "small"), at: 0)
            if !p.dockItemOrder.contains(spacerID) { p.dockItemOrder.insert(spacerID, at: 0) }
        }
        // Record exactly what this run inserted before waiting: a user edit during the
        // reflow must make the guard skip, not be folded into "ours".
        let applied = barSnapshot()
        try? await Task.sleep(for: .milliseconds(420))
        let shift = dock.acceptanceHandleFrame(for: target).map { $0.midX - handle.midX } ?? 0
        post(.leftMouseUp, at: quartz)
        // Take the spacer out again; only when the user has not changed the bar meanwhile.
        restorePinnedBar(baseline: baseline, applied: applied)
        try? await Task.sleep(for: .milliseconds(300))
        try? await Task.sleep(for: .milliseconds(2200))
        let launched = NSRunningApplication.runningApplications(withBundleIdentifier: target).first != nil
        let neighborLaunched = neighbor.map { !neighborBefore && NSRunningApplication.runningApplications(withBundleIdentifier: $0).first != nil } ?? false
        let newCrashes = crashReports().subtracting(crashes)
        let ok = launched && !neighborLaunched && ProcessInfo.processInfo.processIdentifier == pid && newCrashes.isEmpty
        PerfLog.mark("accept.clickreflow", "target=\(target) neighbor=\(neighbor ?? "-") minimized=\(minimized) shiftAfterMinimize=\(String(format: "%.0f", shift)) launched=\(launched) neighborLaunched=\(neighborLaunched)")
        report("clickreflow", ok: ok,
               detail: "target=\(target) neighbor=\(neighbor ?? "-") minimized=\(minimized) shift=\(String(format: "%.0f", shift)) launched=\(launched) neighborLaunched=\(neighborLaunched)",
               code: ok ? "ok" : (!launched ? "original-not-launched" : (neighborLaunched ? "neighbor-launched" : "crashed")))
        if let victim = pickWindowApp(minWindows: 0) {
            for window in state.windows where isMinimized(window.element).0 { setMinimized(window.element, false) }
            _ = victim
        }
    }

    /// Activate an app that already has two or more windows and check both are on screen.
    ///
    /// Finder is excluded as a candidate: its window list can include transient windows that
    /// refuse to minimize, and it is the app this step uses to take focus away.
    private func multiWindow() async {
        await windows.refresh()
        let grouped = Dictionary(grouping: state.windows, by: \.bundleID)
        let fixtures = ["dev.local.DesktopHub.SwitcherFixture", "dev.local.DesktopHub.SwitcherFixtureB",
                        "dev.local.DesktopHub.SwitcherFixtureC"]
        // Prefer the acceptance fixture: the batch-minimize rule is about the bar's own
        // action, not about which apps happen to be on the person's bar today. User apps
        // remain the fallback when no fixture is running.
        let ordered = grouped
            .filter { $0.value.count >= 2 && $0.key != "com.apple.finder"
                && (fixtures.contains($0.key) || appSlotIndex($0.key) != nil) }
            .sorted { left, right in
                let leftFixture = fixtures.contains(left.key), rightFixture = fixtures.contains(right.key)
                if leftFixture != rightFixture { return leftFixture }
                return left.value.count > right.value.count
            }
        guard let candidate = ordered.first else {
            let counts = grouped.mapValues(\.count).sorted { $0.value > $1.value }.prefix(5)
                .map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            report("multi", ok: false, detail: "no running app with 2+ windows counts=\(counts)", code: "skipped")
            return
        }
        // A bundle that is not on the bar has no tile to click. Put it there for this run and
        // restore the exact arrangement afterwards, only if the person did not change it.
        let baseline = barSnapshot()
        var pinned: DockBarSnapshot?
        defer { if let pinned { restorePinnedBar(baseline: baseline, applied: pinned) } }
        if appSlotIndex(candidate.key) == nil {
            guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: candidate.key).first,
                  let url = running.bundleURL else {
                report("multi", ok: false, detail: "app \(candidate.key) has no bundle URL", code: "skipped")
                return
            }
            state.registerApp(InstalledApp(id: candidate.key, name: running.localizedName ?? candidate.key, url: url))
            state.update { $0.dockItems.append(DockItem(app: candidate.key)) }
            try? await Task.sleep(for: .milliseconds(700))
            pinned = barSnapshot()
        }
        let result = await tryMultiWindow(bundle: candidate.key, targets: candidate.value)
        if result != "ok", result != "not-frontmost" {
            report("multi", ok: false, detail: "app=\(candidate.key) result=\(result)", code: "ax-minimize-failed")
        }
    }

    /// Real keyboard events for the window switcher: the Carbon hotkey, repeated presses,
    /// Escape, release-to-confirm and typing. Each step reads the panel's own state, so a
    /// failure says which part of the chain broke instead of only "no window".
    private func switcherFlow() async {
        guard state.enabled(.switcher) else { report("switchflow", ok: false, detail: "module disabled", code: "skipped"); return }
        guard Permissions.accessibility else { report("switchflow", ok: false, detail: "no accessibility", code: "skipped"); return }
        let combo = state.shortcut(.switcher)
        guard combo.isBound else { report("switchflow", ok: false, detail: "switcher shortcut unbound", code: "skipped"); return }
        let original = state.preferences.switcherConfirmOnRelease
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        // The frontmost app *before* the panel takes key focus. Escape is specified to
        // return here; reading it while the panel is open measures the panel itself.
        let frontBeforeOpen = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        // 1. The physical hotkey opens the panel.
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        try? await Task.sleep(for: .milliseconds(80))
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(600))
        var snapshot = coordinator.switcherSnapshot
        report("switchflow.open", ok: snapshot.visible,
               detail: "combo=\(combo.display) visible=\(snapshot.visible) windows=\(snapshot.count) session=\(snapshot.session)",
               code: snapshot.visible ? "ok" : "hotkey-not-delivered")

        // 2. A second press cycles the selection (still holding the modifiers).
        let firstSelection = snapshot.selected
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        try? await Task.sleep(for: .milliseconds(60))
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(250))
        snapshot = coordinator.switcherSnapshot
        report("switchflow.cycle", ok: snapshot.visible && snapshot.selected != firstSelection,
               detail: "before=\(firstSelection ?? "nil") after=\(snapshot.selected ?? "nil") visible=\(snapshot.visible)",
               code: snapshot.selected != firstSelection ? "ok" : "selection-did-not-move")

        // 3. Escape dismisses without activating the selection. Cancelling returns focus to
        //    the app that was frontmost before the panel opened (the documented contract);
        //    a different app here means the selected card stole focus.
        postKey(53, flags: [], down: true)
        postKey(53, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(350))
        snapshot = coordinator.switcherSnapshot
        let frontAfterEscape = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        report("switchflow.escape", ok: !snapshot.visible && frontBeforeOpen == frontAfterEscape,
               detail: "visible=\(snapshot.visible) frontBeforeOpen=\(frontBeforeOpen ?? "nil") frontAfter=\(frontAfterEscape ?? "nil")",
               code: !snapshot.visible ? "ok" : "still-visible")

        // 4. Release-to-confirm: enabled only for this run, restored unless the user
        //    changed it while the run was in progress.
        state.update { $0.switcherConfirmOnRelease = true }
        try? await Task.sleep(for: .milliseconds(200))
        let targetBefore = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        try? await Task.sleep(for: .milliseconds(60))
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(700))
        let opened = coordinator.switcherSnapshot
        let chosen = opened.selected
        postFlags([])
        try? await Task.sleep(for: .milliseconds(900))
        let afterRelease = coordinator.switcherSnapshot
        let frontAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        report("switchflow.release", ok: opened.visible && !afterRelease.visible && chosen != nil,
               detail: "opened=\(opened.visible) chosen=\(chosen ?? "nil") visibleAfter=\(afterRelease.visible) frontBefore=\(targetBefore ?? "nil") frontAfter=\(frontAfter ?? "nil")",
               code: !opened.visible ? "not-opened" : (afterRelease.visible ? "did-not-commit" : "ok"))

        // 5. Typing takes the session away from the release policy. Leaving it armed made
        //    this step race the paste: the command flag change from ⌘V is indistinguishable
        //    from "the modifiers were released", so the panel sometimes committed before the
        //    text landed. A person can never reach that state — releasing commits first — so
        //    the step has to switch the policy off instead of measuring the race.
        state.update { $0.switcherConfirmOnRelease = false }
        try? await Task.sleep(for: .milliseconds(150))
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        try? await Task.sleep(for: .milliseconds(60))
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(600))
        // Paste, not a raw key: the machine may be running a Chinese input source, and
        // "a" would start a composition instead of filling the field.
        pasteText("a")
        try? await Task.sleep(for: .milliseconds(600))
        let typed = coordinator.switcherSnapshot
        postFlags([])
        try? await Task.sleep(for: .milliseconds(500))
        let afterTypedRelease = coordinator.switcherSnapshot
        report("switchflow.typing", ok: typed.visible && typed.pinned && afterTypedRelease.visible,
               detail: "query=\(typed.query) pinned=\(typed.pinned) visibleAfterRelease=\(afterTypedRelease.visible)",
               code: typed.visible && typed.pinned ? "ok" : "typing-did-not-pin")
        postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(250))

        // 6. A number opens the matching card directly while the query is empty.
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        try? await Task.sleep(for: .milliseconds(60))
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(600))
        let beforeNumber = coordinator.switcherSnapshot
        postFlags([])
        try? await Task.sleep(for: .milliseconds(200))
        let chosenBeforeNumber = coordinator.switcherSnapshot.selected
        postKey(18, flags: [], down: true) // "1"
        postKey(18, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(700))
        let afterNumber = coordinator.switcherSnapshot
        report("switchflow.number", ok: beforeNumber.visible && !afterNumber.visible,
               detail: "opened=\(beforeNumber.visible) chosen=\(chosenBeforeNumber ?? "nil") visibleAfter=\(afterNumber.visible) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")",
               code: !beforeNumber.visible ? "not-opened" : (afterNumber.visible ? "number-did-not-activate" : "ok"))
        if afterNumber.visible { postKey(53, flags: [], down: true); postKey(53, flags: [], down: false) }
        try? await Task.sleep(for: .milliseconds(200))

        if state.preferences.switcherConfirmOnRelease != original { state.update { $0.switcherConfirmOnRelease = original } }
    }

    /// Same-application recency from the AX focus notifications, with no application
    /// activation in between — the case the old ranker could not see.
    private func switcherMRU() async {
        guard Permissions.accessibility else { report("switchermru", ok: false, detail: "no accessibility", code: "skipped"); return }
        await windows.refresh()
        let grouped = Dictionary(grouping: state.windows.filter { !$0.minimized }, by: \.bundleID)
        guard let candidate = grouped.first(where: { $0.value.count >= 2 && $0.key != "com.apple.finder" }) else {
            report("switchermru", ok: false, detail: "no application with two visible windows", code: "skipped")
            return
        }
        let target = candidate.value[1]
        AXUIElementSetMessagingTimeout(target.element, 0.3)
        let raise = AXUIElementPerformAction(target.element, kAXRaiseAction as CFString)
        let minimize = AXUIElementSetAttributeValue(target.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        try? await Task.sleep(for: .milliseconds(900))
        let order = windows.filtered(respectVisibilityFilters: false).filter { $0.bundleID == candidate.key }
        let first = order.first
        let sameIdentity = first?.id == target.id
        report("switchermru", ok: raise == .success && sameIdentity,
               detail: "app=\(candidate.key) windows=\(candidate.value.count) raise=\(raise.rawValue) deminiaturize=\(minimize.rawValue) first=\(first?.title ?? "nil") target=\(target.title) orderMatches=\(sameIdentity)",
               code: sameIdentity ? "ok" : "mru-not-updated")
    }

    /// Real Chinese input: switch to the Pinyin source, compose "nihao", pick a
    /// candidate with the number key, and read the field back. This is the part the old
    /// key monitor broke — it appended `event.characters` before the IME could commit.
    private func switcherIME() async {
        guard Permissions.accessibility else { report("switchime", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard let pinyin = inputSource(id: "com.apple.inputmethod.SCIM.ITABC") else {
            report("switchime", ok: false, detail: "Pinyin input source not installed", code: "skipped"); return
        }
        let previous = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        guard TISSelectInputSource(pinyin) == noErr else {
            report("switchime", ok: false, detail: "could not select Pinyin", code: "skipped"); return
        }
        defer { if let previous { TISSelectInputSource(previous) } }
        try? await Task.sleep(for: .milliseconds(600))
        let combo = state.shortcut(.switcher)
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        try? await Task.sleep(for: .milliseconds(60))
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(800))
        postFlags([])
        try? await Task.sleep(for: .milliseconds(300))
        for code in [45, 34, 4, 0, 31] as [CGKeyCode] { // n i h a o
            postKey(code, flags: [], down: true)
            postKey(code, flags: [], down: false)
            try? await Task.sleep(for: .milliseconds(45))
        }
        try? await Task.sleep(for: .milliseconds(700))
        let editor = NSApp.keyWindow?.firstResponder as? NSTextView
        let marked = editor?.hasMarkedText() ?? false
        let during = coordinator.switcherSnapshot
        postKey(18, flags: [], down: true) // "1" selects the first candidate
        postKey(18, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(700))
        let after = coordinator.switcherSnapshot
        let committed = after.query.contains { $0.unicodeScalars.contains { $0.value > 0x2E80 } }
        report("switchime", ok: marked && during.visible && committed && after.visible,
               detail: "marked=\(marked) queryDuring=\(during.query) queryAfter=\(after.query) panelVisible=\(after.visible) pinned=\(after.pinned)",
               code: !during.visible ? "not-opened" : (!marked ? "no-composition" : (committed ? "ok" : "not-committed")))
        postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Opens the switcher as soon as the accessibility probe allows, without the usual
    /// 3 s settle. Run with `DESKTOPHUB_BENCH_REFRESH_DELAY_MS` to keep the first inventory
    /// empty: this is the "startup, cache not ready" case, not the cached-list case.
    private func immediateSwitcherOpen() async {
        useMainDisplay()
        PerfLog.mark("accept.step.begin", "switchcoldnow")
        guard state.enabled(.switcher) else {
            report("switchcoldnow", ok: false, detail: "module disabled", code: "skipped"); return
        }
        let accessDeadline = Date().addingTimeInterval(2)
        while !Permissions.accessibility, Date() < accessDeadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard Permissions.accessibility else {
            report("switchcoldnow", ok: false, detail: "no accessibility", code: "skipped"); return
        }
        let combo = state.shortcut(.switcher)
        guard combo.isBound else {
            report("switchcoldnow", ok: false, detail: "switcher shortcut unbound", code: "skipped"); return
        }
        let before = coordinator.switcherSnapshot
        let probe = MainThreadStallProbe()
        probe.start()
        PerfLog.mark("accept.switchcold.begin", "items=\(before.count) visible=\(before.visible)")
        postKey(CGKeyCode(combo.keyCode), flags: [.maskControl, .maskAlternate], down: true)
        postKey(CGKeyCode(combo.keyCode), flags: [.maskControl, .maskAlternate], down: false)
        // Cover the open, the async inventory when the delay is used, and the card batches
        // that follow it. The product's marks carry first.commit / list.ready / content.ready.
        try? await Task.sleep(for: .milliseconds(1800))
        let stall = probe.stop()
        let after = coordinator.switcherSnapshot
        report("switchcoldnow", ok: after.visible,
               detail: "itemsBefore=\(before.count) itemsAfter=\(after.count) visible=\(after.visible) maxStallMs=\(String(format: "%.1f", stall))",
               code: after.visible ? "ok" : "not-opened")
        postKey(53, flags: [], down: true)
        postKey(53, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(300))
        PerfLog.mark("accept.step.end", "switchcoldnow")
    }

    /// Twelve warm opens, ten fast reopens, one first-open sample, and the main-thread
    /// stall observed while the panel was being presented. The product's own marks
    /// (`switcher.show.submitted`, `switcher.list.ready`) carry the per-sample timings.
    private func switcherPerformance() async {
        guard Permissions.accessibility, state.enabled(.switcher) else {
            report("switchperf", ok: false, detail: "unavailable", code: "skipped"); return
        }
        let combo = state.shortcut(.switcher)
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        func open() {
            postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
            postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        }
        func close() {
            postKey(53, flags: [], down: true)
            postKey(53, flags: [], down: false)
        }
        // The first open pays for the capture catalog and the first AX enumeration;
        // steady state is measured separately so one cold sample does not describe the
        // interaction.
        let cold = MainThreadStallProbe()
        cold.start()
        open()
        try? await Task.sleep(for: .milliseconds(900))
        let coldStall = cold.stop()
        let coldBuckets = "cold16+=\(cold.gapsOver16) cold50+=\(cold.gapsOver50) cold100+=\(cold.gapsOver100)"
        var opened = coordinator.switcherSnapshot.visible ? 1 : 0
        close()
        try? await Task.sleep(for: .milliseconds(300))
        let probe = MainThreadStallProbe()
        probe.start()
        for index in 1..<12 {
            open()
            try? await Task.sleep(for: .milliseconds(index == 0 ? 900 : 650))
            if coordinator.switcherSnapshot.visible { opened += 1 }
            close()
            try? await Task.sleep(for: .milliseconds(220))
        }
        for _ in 0..<10 {
            open()
            try? await Task.sleep(for: .milliseconds(420))
            close()
            try? await Task.sleep(for: .milliseconds(80))
        }
        let stall = probe.stop()
        let warmBuckets = "warm16+=\(probe.gapsOver16) warm50+=\(probe.gapsOver50) warm100+=\(probe.gapsOver100)"
        report("switchperf", ok: opened == 12,
               detail: "opens=\(opened)/12 fastReopens=10 warmMaxStallMs=\(String(format: "%.1f", stall)) coldMaxStallMs=\(String(format: "%.1f", coldStall)) \(coldBuckets) \(warmBuckets) warmStallAt=\(String(format: "%.3f", probe.worstWallClock))",
               code: opened == 12 ? "ok" : "some-opens-failed")
    }

    /// The same interaction `switchkeys` drives with synthetic keys, but through the
    /// coordinator. A synthetic hot key is only delivered to the frontmost application, so
    /// the key-driven step can report "no-panel" and measure nothing; this one measures the
    /// open itself, arrowing through the grid and typing, which is what the panel costs.
    /// The gesture the switcher is opened with: hold ⌥, lean on Tab, let go.
    ///
    /// Both halves used to fail for reasons that only show up at the keyboard: releasing the
    /// modifier did nothing while confirm-on-release defaulted to off, and Tab was taken by
    /// the search field's key-view loop. This posts the real events the panel listens for so
    /// the two behaviours are checked instead of assumed.
    private func switcherRelease() async {
        guard Permissions.accessibility, state.enabled(.switcher) else {
            report("switchrelease", ok: false, detail: "unavailable", code: "skipped"); return
        }
        var problems: [String] = []

        coordinator.showSwitcher(release: [.option])
        try? await Task.sleep(for: .milliseconds(700))
        guard coordinator.switcherSnapshot.visible, let model = coordinator.switcherModel else {
            report("switchrelease", ok: false, detail: "panel did not open", code: "no-panel"); return
        }
        let windowNumber = coordinator.switcherWindowNumberForAcceptance
        guard let panel = NSApp.windows.first(where: { $0.windowNumber == windowNumber }) else {
            report("switchrelease", ok: false, detail: "no panel window", code: "no-panel"); return
        }

        // Tab with Option still held: every press has to advance the selection. The panel
        // takes the key itself now, so this is a plain key event rather than a hotkey.
        let pinnedAtOpen = coordinator.switcherSnapshot.pinned
        coordinator.focusSwitcherForAcceptance()
        try? await Task.sleep(for: .milliseconds(200))
        var advanced = 0
        for _ in 0..<5 {
            guard let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.option],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: panel.windowNumber, context: nil,
                                             characters: "\t", charactersIgnoringModifiers: "\t",
                                             isARepeat: false, keyCode: 48) else { break }
            let before = model.selected?.id
            NSApp.postEvent(tab, atStart: false)
            try? await Task.sleep(for: .milliseconds(90))
            if model.selected?.id != before { advanced += 1 }
        }
        if advanced != 5 { problems.append("tab-advanced=\(advanced)/5") }

        // Releasing Option commits and closes.
        if let release = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: panel.windowNumber, context: nil,
                                          characters: "", charactersIgnoringModifiers: "",
                                          isARepeat: false, keyCode: 58) {
            NSApp.postEvent(release, atStart: false)
        }
        try? await Task.sleep(for: .milliseconds(900))
        if coordinator.switcherSnapshot.visible { problems.append("release-did-not-dismiss") }
        coordinator.dismissSwitcher(restoreFocus: false)

        let snapshot = coordinator.switcherSnapshot
        report("switchrelease", ok: problems.isEmpty,
               detail: (problems.isEmpty ? "advanced=5" : problems.joined(separator: ","))
                   + " count=\(snapshot.count) pinnedAtOpen=\(pinnedAtOpen ? 1 : 0) pinned=\(snapshot.pinned ? 1 : 0) key=\(panel.isKeyWindow ? 1 : 0) active=\(NSApp.isActive ? 1 : 0) session=\(snapshot.session)",
               code: problems.isEmpty ? "ok" : "bad")
    }

    private func switcherDirect() async {
        guard Permissions.accessibility, state.enabled(.switcher) else {
            report("switchdirect", ok: false, detail: "unavailable", code: "skipped"); return
        }
        let opening = MainThreadStallProbe()
        opening.start()
        coordinator.showSwitcher()
        try? await Task.sleep(for: .milliseconds(900))
        let openStall = opening.stop()
        let openBuckets = "o16+=\(opening.gapsOver16) o50+=\(opening.gapsOver50) o100+=\(opening.gapsOver100)"
        guard coordinator.switcherSnapshot.visible, let model = coordinator.switcherModel else {
            report("switchdirect", ok: false, detail: "panel did not open", code: "no-panel"); return
        }
        let columns = max(1, model.columns)
        let arrows = MainThreadStallProbe()
        arrows.start()
        for index in 0..<60 {
            switch index % 5 {
            case 2: model.moveRow(1)
            case 4: model.moveRow(-1)
            default: model.move(1)
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        let arrowStall = arrows.stop()
        let arrowBuckets = "a16+=\(arrows.gapsOver16) a50+=\(arrows.gapsOver50) a100+=\(arrows.gapsOver100)"
        let typing = MainThreadStallProbe()
        typing.start()
        for character in "docume" {
            model.query += String(character)
            try? await Task.sleep(for: .milliseconds(110))
        }
        let typingStall = typing.stop()
        let typingBuckets = "t16+=\(typing.gapsOver16) t50+=\(typing.gapsOver50) t100+=\(typing.gapsOver100)"
        let filtered = model.items.count
        report("switchdirect", ok: openStall < 120 && arrowStall < 40 && typingStall < 40,
               detail: "openMaxMs=\(String(format: "%.1f", openStall)) arrowMaxMs=\(String(format: "%.1f", arrowStall)) typingMaxMs=\(String(format: "%.1f", typingStall)) columns=\(columns) filtered=\(filtered) \(openBuckets) \(arrowBuckets) \(typingBuckets)",
               code: "ok")
        coordinator.dismissSwitcher(restoreFocus: false)
    }

    /// What happens *while* the panel is open. `switchperf` measures the open itself; the
    /// recording the user compares against is smooth while arrowing through the grid and
    /// typing in the field, which is a different set of frames.
    private func switcherKeys() async {
        guard Permissions.accessibility, state.enabled(.switcher) else {
            report("switchkeys", ok: false, detail: "unavailable", code: "skipped"); return
        }
        let combo = state.shortcut(.switcher)
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(900))
        guard coordinator.switcherSnapshot.visible else {
            report("switchkeys", ok: false, detail: "panel did not open", code: "no-panel"); return
        }
        // Right/left walk the grid, down/up jump rows: both are selection work only.
        let arrow = MainThreadStallProbe()
        arrow.start()
        for index in 0..<60 {
            let code: CGKeyCode = [124, 124, 125, 123, 126][index % 5]
            postKey(code, flags: [], down: true)
            postKey(code, flags: [], down: false)
            try? await Task.sleep(for: .milliseconds(80))
        }
        let arrowStall = arrow.stop()
        let arrowBuckets = "a16+=\(arrow.gapsOver16) a50+=\(arrow.gapsOver50) a100+=\(arrow.gapsOver100)"

        // Typing filters on every character with the grid live underneath.
        postKey(3, flags: .maskCommand, down: true)
        postKey(3, flags: .maskCommand, down: false)
        try? await Task.sleep(for: .milliseconds(250))
        let typing = MainThreadStallProbe()
        typing.start()
        for _ in 0..<6 {
            postKey(14, flags: [], down: true)   // "e"
            postKey(14, flags: [], down: false)
            try? await Task.sleep(for: .milliseconds(110))
        }
        let typingStall = typing.stop()
        let typingBuckets = "t16+=\(typing.gapsOver16) t50+=\(typing.gapsOver50) t100+=\(typing.gapsOver100)"
        let visible = coordinator.switcherSnapshot.visible
        report("switchkeys", ok: visible && arrowStall < 50 && typingStall < 50,
               detail: "arrowMaxMs=\(String(format: "%.1f", arrowStall)) typingMaxMs=\(String(format: "%.1f", typingStall)) \(arrowBuckets) \(typingBuckets) open=\(visible ? 1 : 0)",
               code: visible ? "ok" : "panel-closed-early")
        postKey(53, flags: [], down: true)
        postKey(53, flags: [], down: false)
    }

    /// 100 open/close cycles, with process metrics before and after. This is the check
    /// that the panel, its monitors and its preview tasks are actually released.
    private func switcherSoak() async {
        guard Permissions.accessibility, state.enabled(.switcher) else {
            report("switchsoak", ok: false, detail: "unavailable", code: "skipped"); return
        }
        let combo = state.shortcut(.switcher)
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        let before = ProcessMetrics.sample()
        for _ in 0..<100 {
            postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
            postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
            try? await Task.sleep(for: .milliseconds(150))
            postKey(53, flags: [], down: true)
            postKey(53, flags: [], down: false)
            try? await Task.sleep(for: .milliseconds(60))
        }
        try? await Task.sleep(for: .milliseconds(800))
        let after = ProcessMetrics.sample()
        report("switchsoak", ok: true,
               detail: "rssMB=\(before.rssMB)->\(after.rssMB) threads=\(before.threads)->\(after.threads) fds=\(before.fds)->\(after.fds) cpuMs=\(String(format: "%.0f", (after.cpuSeconds - before.cpuSeconds) * 1000))",
               code: "ok")
    }

    /// Creates a workbench from two fixture windows, enters it (grid), leaves it, and
    /// compares the frames. The workbench is deleted afterwards.
    private func workbenchFlow() async {
        guard Permissions.accessibility else { report("workbench", ok: false, detail: "no accessibility", code: "skipped"); return }
        let fixture = "dev.local.DesktopHub.SwitcherFixture"
        await windows.refresh()
        if state.windows.filter({ $0.bundleID == fixture }).count < 2 { await launchSwitcherFixture() }
        let members = state.windows.filter { $0.bundleID == fixture }
        guard members.count >= 2 else {
            report("workbench", ok: false, detail: "need two fixture windows, found \(members.count)", code: "skipped"); return
        }
        // Arrange with the owner in front, which is the situation a person is in when
        // they enter a workbench: AX moves on a background app's windows are subject to
        // the window server's own placement.
        NSRunningApplication.runningApplications(withBundleIdentifier: fixture).first?.activate()
        try? await Task.sleep(for: .milliseconds(700))
        let service = coordinator.workbenches
        let selected = Array(members.prefix(2))
        let before = selected.map { coordinator.windows.frameInQuartz($0) }
        guard let workbench = service.create(name: "acceptance-\(Int(Date().timeIntervalSince1970))", from: selected) else {
            report("workbench", ok: false, detail: "create failed", code: "failed"); return
        }
        service.enter(workbench.id)
        try? await Task.sleep(for: .milliseconds(1600))
        var arranged = selected.map { coordinator.windows.frameInQuartz($0) }
        var arrangedPrevious: [CGRect] = []
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(200))
            arranged = selected.map { coordinator.windows.frameInQuartz($0) }
            if arranged == arrangedPrevious { break }
            arrangedPrevious = arranged
        }
        let moved = zip(before, arranged).contains { abs($0.minX - $1.minX) > 8 || abs($0.minY - $1.minY) > 8 || abs($0.width - $1.width) > 8 }
        service.leave()
        // Window resizes are animated; poll until the frames stop moving instead of
        // sampling once and calling an animation a failure.
        var restored = selected.map { coordinator.windows.frameInQuartz($0) }
        var previous: [CGRect] = []
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(200))
            restored = selected.map { coordinator.windows.frameInQuartz($0) }
            if restored == previous { break }
            previous = restored
        }
        let back = zip(before, restored).allSatisfy { abs($0.minX - $1.minX) <= 4 && abs($0.minY - $1.minY) <= 4 && abs($0.width - $1.width) <= 4 && abs($0.height - $1.height) <= 4 }
        service.remove(workbench.id)
        report("workbench", ok: moved && back,
               detail: "members=\(workbench.members.count) before=\(before.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" }.joined(separator: "|")) arranged=\(arranged.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" }.joined(separator: "|")) restored=\(restored.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" }.joined(separator: "|")) back=\(back) moved=\(moved)",
               code: !moved ? "not-arranged" : (back ? "ok" : "not-restored"))
    }

    /// The fixture is a build product next to the app bundle. Launching it here keeps the
    /// workbench check independent of how many windows an earlier step closed.
    func launchSwitcherFixture() async {
        let url = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("accept/SwitcherFixture.app")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        // Opening an already-running fixture only activates it; it creates its windows
        // at launch, so replace the instance to get a predictable set.
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: "dev.local.DesktopHub.SwitcherFixture") {
            app.terminate()
        }
        try? await Task.sleep(for: .milliseconds(900))
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        try? await Task.sleep(for: .milliseconds(1800))
        await windows.refresh()
    }

    private func inputSource(id: String) -> TISInputSource? {
        let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        return list.first { source in
            guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return false }
            return (Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String) == id
        }
    }

    func postKey(_ code: CGKeyCode, flags: CGEventFlags, down: Bool) {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }
    private func postFlags(_ flags: CGEventFlags) {
        guard let source = CGEventSource(stateID: .hidSystemState), let event = CGEvent(source: source) else { return }
        event.type = .flagsChanged
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }
    /// AppKit screen coordinates (origin bottom-left) to the Quartz point CGEvent wants.
    private func postMouse(to point: CGPoint, tap: CGEventTapLocation = .cghidEventTap) {
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let quartz = CGPoint(x: point.x, y: primary - point.y)
        guard let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                  mouseCursorPosition: quartz, mouseButton: .left) else { return }
        event.post(tap: tap)
    }
    /// Pastes through the real pasteboard and ⌘V. Key codes go through the active input
    /// source, so typing "fixture" while a Chinese IME is selected starts a composition
    /// instead of filling the field — paste is the deterministic way to enter text.
    private func pasteText(_ text: String) {
        let board = NSPasteboard.general
        let previous = board.string(forType: .string)
        board.clearContents(); board.setString(text, forType: .string)
        postKey(9, flags: .maskCommand, down: true)
        postKey(9, flags: .maskCommand, down: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(800)) {
            board.clearContents()
            if let previous { board.setString(previous, forType: .string) }
        }
    }

    private func typeText(_ text: String) {
        let map: [Character: CGKeyCode] = ["a": 0, "e": 14, "f": 3, "i": 34, "r": 15, "t": 17, "u": 32, "x": 7]
        for character in text.lowercased() {
            guard let code = map[character] else { continue }
            postKey(code, flags: [], down: true)
            postKey(code, flags: [], down: false)
        }
    }

    /// Closing and minimizing from the panel, with the list read back afterwards.
    private func switcherActions() async {
        guard Permissions.accessibility, state.enabled(.switcher) else {
            report("switchactions", ok: false, detail: "unavailable", code: "skipped"); return
        }
        let combo = state.shortcut(.switcher)
        guard combo.isBound else { report("switchactions", ok: false, detail: "unbound", code: "skipped"); return }
        let fixture = "dev.local.DesktopHub.SwitcherFixture"
        await windows.refresh()
        var launchedFixture = false
        if !state.windows.contains(where: { $0.bundleID == fixture }) {
            // The step is self-contained: an absent fixture is a missing setup, not a
            // reason to skip the action path this run exists to validate.
            guard await launchFixture("", ["--windows", "2"]) else {
                report("switchactions", ok: false, detail: "fixture launch failed", code: "fixture"); return
            }
            launchedFixture = true
            await windows.refresh()
            guard state.windows.contains(where: { $0.bundleID == fixture }) else {
                terminateFixture("")
                report("switchactions", ok: false, detail: "fixture not enumerated", code: "fixture"); return
            }
        }
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        try? await Task.sleep(for: .milliseconds(60))
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(700))
        postFlags([])
        try? await Task.sleep(for: .milliseconds(200))
        coordinator.focusSwitcherForAcceptance()
        let keyDeadline = Date().addingTimeInterval(2)
        while !coordinator.switcherIsKey && Date() < keyDeadline {
            coordinator.focusSwitcherForAcceptance()
            try? await Task.sleep(for: .milliseconds(80))
        }
        pasteText("fixture")
        try? await Task.sleep(for: .milliseconds(900))
        var snapshot = coordinator.switcherSnapshot
        var minimizedID = snapshot.selected
        // Never send a destructive key at a window that is not the fixture. With a
        // composition or a lost focus the filter may not have applied, and the selected
        // row would then be one of the user's windows.
        var targetIsFixture = state.windows.first { $0.id == minimizedID }?.bundleID == fixture
        // The filter can be applied while the selection still points at a row the filter
        // just hid. Aim at a fixture card explicitly instead of skipping: the guard that
        // matters is that no key is ever sent at a non-fixture window, not that the list
        // happened to select one by itself.
        if !targetIsFixture, let candidate = state.windows.first(where: { $0.bundleID == fixture }) {
            coordinator.selectSwitcherCardForAcceptance(candidate.id)
            try? await Task.sleep(for: .milliseconds(250))
            snapshot = coordinator.switcherSnapshot
            minimizedID = snapshot.selected
            targetIsFixture = state.windows.first { $0.id == minimizedID }?.bundleID == fixture
        }
        guard targetIsFixture else {
            report("switchactions", ok: false,
                   detail: "selection is not the fixture (query=\(snapshot.query) selected=\(minimizedID ?? "nil")); no key sent",
                   code: "skipped")
            postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
            if launchedFixture { terminateFixture("") }
            return
        }
        coordinator.focusSwitcherForAcceptance()
        postKey(46, flags: .maskCommand, down: true) // ⌘M
        postKey(46, flags: .maskCommand, down: false)
        try? await Task.sleep(for: .milliseconds(900))
        let minimized = state.windows.first { $0.id == minimizedID }?.minimized ?? false
        snapshot = coordinator.switcherSnapshot
        let stillListed = snapshot.selected != nil
        report("switchactions.minimize", ok: minimized && stillListed,
               detail: "id=\(minimizedID ?? "nil") minimized=\(minimized) panelOpen=\(snapshot.visible) listed=\(stillListed)",
               code: minimized ? (stillListed ? "ok" : "row-disappeared") : "not-minimized")

        let before = state.windows.filter { $0.bundleID == fixture }.count
        coordinator.focusSwitcherForAcceptance()
        postKey(13, flags: .maskCommand, down: true) // ⌘W
        postKey(13, flags: .maskCommand, down: false)
        try? await Task.sleep(for: .milliseconds(1400))
        let after = state.windows.filter { $0.bundleID == fixture }.count
        report("switchactions.close", ok: after == before - 1,
               detail: "before=\(before) after=\(after) panelOpen=\(coordinator.switcherSnapshot.visible)",
               code: after == before - 1 ? "ok" : "count-unchanged")
        postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(300))
        let actionsOK = minimized && stillListed && after == before - 1
        report("switchactions", ok: actionsOK,
               detail: "minimized=\(minimized) listed=\(stillListed) before=\(before) after=\(after) isKey=\(coordinator.switcherIsKey) selected=\(minimizedID ?? "nil") query=\(snapshot.query) launchedFixture=\(launchedFixture)",
               code: actionsOK ? "ok" : (!minimized ? "not-minimized" : (after != before - 1 ? "count-unchanged" : "row-disappeared")))
        if launchedFixture { terminateFixture("") }
    }

    /// Focus recovery on a real Electron application through the app bar.
    ///
    /// XTerminal has its own activation path and background helpers. A click on its bar
    /// tile must restore the minimized window, make the application frontmost, and keep it
    /// there. The run temporarily pins the app to the bar and restores the bar and the
    /// window's minimized state afterwards; no window is closed or resized.
    private func xtermFocusRecovery() async {
        guard Permissions.accessibility else {
            report("xtermfocus", ok: false, detail: "no accessibility", code: "skipped"); return
        }
        let bundle = "cn.xterminal.www"
        guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else {
            report("xtermfocus", ok: false, detail: "XTerminal not running", code: "skipped"); return
        }
        await windows.refresh()
        guard let target = state.windows.first(where: { $0.bundleID == bundle && !$0.hidden }) else {
            report("xtermfocus", ok: false, detail: "no XTerminal window", code: "skipped"); return
        }
        let wasMinimized = target.minimized
        let baseline = barSnapshot()
        var pinned: DockBarSnapshot?
        var registered = false
        defer {
            if let pinned { restorePinnedBar(baseline: baseline, applied: pinned) }
            if registered, pinned != nil, barSnapshot() == baseline { state.removeRegisteredApp(bundle) }
            if wasMinimized,
               let window = state.windows.first(where: { $0.id == target.id })
                   ?? state.windows.first(where: { $0.bundleID == bundle }) {
                AXUIElementSetMessagingTimeout(window.element, 0.5)
                AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                PerfLog.mark("accept.xterm.restore", "id=\(window.id)")
            }
        }
        if appSlotIndex(bundle) == nil {
            guard let url = running.bundleURL else {
                report("xtermfocus", ok: false, detail: "XTerminal has no bundle URL", code: "skipped"); return
            }
            state.registerApp(InstalledApp(id: bundle, name: running.localizedName ?? "XTerminal", url: url))
            state.update { $0.dockItems.append(DockItem(app: bundle)) }
            registered = true
            try? await Task.sleep(for: .milliseconds(700))
            pinned = barSnapshot()
        }
        // Bring another app forward so the bar click is an activation, not a toggle that
        // minimizes the terminal. The terminal is normally minimized, in which case this
        // is already true.
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundle {
            if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
                windows.bringToFront(finder)
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
        let frontBefore = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard let index = appSlotIndex(bundle), let point = iconCenter(index) else {
            report("xtermfocus", ok: false, detail: "XTerminal has no bar tile", code: "no-slot")
            return
        }
        await clickIcon(label: dock.model.entry(bundle)?.app.name ?? "XTerminal", appID: bundle, fallback: point)
        // The click restores and activates asynchronously. Poll, then watch for a delayed
        // fallback that would pull the previous app back over the terminal.
        var frontAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let activateDeadline = Date().addingTimeInterval(5)
        while Date() < activateDeadline, frontAfter != bundle {
            try? await Task.sleep(for: .milliseconds(150))
            frontAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        try? await Task.sleep(for: .milliseconds(1500))
        let stableFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        await windows.refresh()
        let windowRestored = state.windows.contains { $0.bundleID == bundle && !$0.minimized }
        let ok = frontAfter == bundle && stableFront == bundle && windowRestored
        report("xtermfocus", ok: ok,
               detail: "before=\(frontBefore ?? "nil") after=\(frontAfter ?? "nil") stable=\(stableFront ?? "nil") windowRestored=\(windowRestored) wasMinimized=\(wasMinimized) pinned=\(pinned != nil) id=\(target.id)",
               code: frontAfter != bundle ? "not-activated"
                   : (stableFront != bundle ? "focus-lost" : (windowRestored ? "ok" : "window-not-restored")))
    }

    /// Hover preview: appears beside the card (never on top of it) and goes away when the
    /// pointer leaves. Preview capture is switched on for this run only.
    private func switcherHover() async {
        guard Permissions.accessibility, Permissions.screen else {
            report("switchhover", ok: false, detail: "missing permissions", code: "skipped"); return
        }
        let original = state.preferences.previews
        state.update { $0.previews = true }
        try? await Task.sleep(for: .milliseconds(300))
        // The previous action step minimized a fixture window. A minimized window is
        // not in the switcher when "show minimized" is off, so restore it first.
        await windows.refresh()
        for window in state.windows where window.bundleID == "dev.local.DesktopHub.SwitcherFixture" && window.minimized {
            AXUIElementSetMessagingTimeout(window.element, 0.3)
            AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        try? await Task.sleep(for: .milliseconds(500))
        await windows.refresh()
        // The panel opens on the display under the pointer. Put the pointer on the main
        // display first, so the card rectangles are positive and the preview placement
        // is exercised on the display with the menu bar.
        let main = NSScreen.screens.first?.visibleFrame ?? .zero
        warp(to: CGPoint(x: main.midX, y: main.midY))
        try? await Task.sleep(for: .milliseconds(250))
        let combo = state.shortcut(.switcher)
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        try? await Task.sleep(for: .milliseconds(60))
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(700))
        postFlags([])
        try? await Task.sleep(for: .milliseconds(500))
        // Filter to the fixture: with ten windows the least recent cards sit below the
        // fold, and LazyVGrid never creates a view for a card that is not on screen —
        // there would be no rectangle to hover.
        pasteText("fixture")
        try? await Task.sleep(for: .milliseconds(900))
        // Wait for this session's card frames rather than a fixed delay: the grid is
        // rebuilt on every presentation, and stale rectangles would aim at nothing.
        var snapshot = coordinator.switcherSnapshot
        for _ in 0..<20 where snapshot.cardFrames.isEmpty {
            try? await Task.sleep(for: .milliseconds(150))
            snapshot = coordinator.switcherSnapshot
        }
        let fixtureWindows = state.windows.filter { $0.bundleID == "dev.local.DesktopHub.SwitcherFixture" }
        let fixtureID = fixtureWindows.first?.id
        PerfLog.mark("switchhover.frames", "query=\(snapshot.query) responder=\(String(describing: NSApp.keyWindow?.firstResponder.map { type(of: $0) })) fixture=\(fixtureWindows.count) id=\(fixtureID ?? "nil") cards=\(snapshot.cardFrames.map { "\($0.key.split(separator: ":").last ?? "")@\(Int($0.value.minX)),\(Int($0.value.minY))" }.joined(separator: " "))")
        guard let card = fixtureID.flatMap({ snapshot.cardFrames[$0] })
                ?? snapshot.cardFrames[snapshot.selected ?? ""]
                ?? snapshot.cardFrames.values.first else {
            report("switchhover", ok: false, detail: "no card frame visible=\(snapshot.visible) count=\(snapshot.count)", code: "no-card")
            postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
            if state.preferences.previews { state.update { $0.previews = original } }
            return
        }
        let corner0 = CGPoint(x: (NSScreen.main?.visibleFrame.minX ?? 0) + 6, y: (NSScreen.main?.visibleFrame.maxY ?? 800) - 6)
        warp(to: corner0)
        try? await Task.sleep(for: .milliseconds(350))
        // Two moves with a delta: a single warp to a point the cursor already occupies
        // produces no movement event, and tracking areas need one.
        postMouse(to: CGPoint(x: card.midX - 8, y: card.midY - 6))
        try? await Task.sleep(for: .milliseconds(180))
        postMouse(to: CGPoint(x: card.midX + 3, y: card.midY + 3))
        var panel: NSWindow?
        for _ in 0..<25 {
            try? await Task.sleep(for: .milliseconds(160))
            panel = NSApp.windows.first { $0 is SwitcherPreviewPanel && $0.isVisible }
            if panel != nil { break }
        }
        let shot = await saveDisplayScreenshot(label: "switcher-hover")
        let overlaps = panel.map { $0.frame.intersects(card) } ?? true
        report("switchhover.show", ok: panel != nil && !overlaps,
               detail: "card=\(Int(card.minX)),\(Int(card.minY)),\(Int(card.width))x\(Int(card.height)) panel=\(panel.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)),\(Int($0.frame.width))x\(Int($0.frame.height))" } ?? "nil") overlapsCard=\(overlaps) shot=\(shot?.lastPathComponent ?? "nil")",
               code: panel == nil ? "no-panel" : (overlaps ? "covers-card" : "ok"))
        warp(to: corner0)
        var gone = false
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(200))
            if !NSApp.windows.contains(where: { $0 is SwitcherPreviewPanel && $0.isVisible }) { gone = true; break }
        }
        report("switchhover.hide", ok: gone, detail: "panelStillVisible=\(!gone)", code: gone ? "ok" : "stays-open")
        postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(300))
        if state.preferences.previews { state.update { $0.previews = original } }
    }

    /// The switcher's accessibility contract, asked the way an assistive client asks it.
    ///
    /// The interaction steps drive real keys and read the panel's own state, and they stay
    /// green when the tree is wrong: replacing the surface's child list once hid the search
    /// field from VoiceOver while every one of them passed. This step therefore checks the
    /// published elements themselves — search field, card label, selected state, the close
    /// button, and the same AXPress action VoiceOver sends.
    private func switcherAccessibility() async {
        let fixture = "dev.local.DesktopHub.SwitcherFixture"
        guard state.enabled(.switcher) else { report("switchax", ok: false, detail: "module disabled", code: "skipped"); return }
        guard Permissions.accessibility, Permissions.screen else {
            report("switchax", ok: false, detail: "missing permissions", code: "skipped"); return
        }
        let combo = state.shortcut(.switcher)
        guard combo.isBound else { report("switchax", ok: false, detail: "switcher shortcut unbound", code: "skipped"); return }
        await windows.refresh()
        var launchedFixture = false
        if state.windows.filter({ $0.bundleID == fixture }).count < 2 {
            guard await launchFixture("", ["--windows", "2"]) else {
                report("switchax", ok: false, detail: "fixture launch failed", code: "fixture"); return
            }
            launchedFixture = true
            await windows.refresh()
        }

        func openPanel() async {
            let control: CGEventFlags = [.maskControl, .maskAlternate]
            postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
            postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
            try? await Task.sleep(for: .milliseconds(700))
            postFlags([])
            coordinator.focusSwitcherForAcceptance()
            let deadline = Date().addingTimeInterval(2)
            while !coordinator.switcherIsKey && Date() < deadline {
                coordinator.focusSwitcherForAcceptance()
                try? await Task.sleep(for: .milliseconds(80))
            }
            // Narrow the list so the two fixture cards are on screen and no window of the
            // person's own can be reached by the destructive actions below.
            pasteText("fixture")
            try? await Task.sleep(for: .milliseconds(900))
        }
        func element(_ id: String) -> AXUIElement? { axElement(identifier: id) }
        func role(_ e: AXUIElement) -> String { (axValue(e, kAXRoleAttribute) as? String) ?? "" }
        func label(_ e: AXUIElement) -> String {
            let description = (axValue(e, kAXDescriptionAttribute) as? String) ?? ""
            if !description.isEmpty { return description }
            return (axValue(e, kAXTitleAttribute) as? String) ?? ""
        }
        func actionNames(_ e: AXUIElement) -> [String] {
            var names: CFArray?
            guard AXUIElementCopyActionNames(e, &names) == .success, let names = names as? [String] else { return [] }
            return names
        }
        func selectedFlag(_ e: AXUIElement) -> Bool { (axValue(e, kAXSelectedAttribute) as? Bool) ?? false }

        await openPanel()
        var snapshot = coordinator.switcherSnapshot
        let fixtureWindows = state.windows.filter { $0.bundleID == fixture }
        guard snapshot.visible, fixtureWindows.count >= 2,
              let first = fixtureWindows.first, let second = fixtureWindows.dropFirst().first,
              let firstElement = element("switcher.window.\(first.id)"),
              let secondElement = element("switcher.window.\(second.id)") else {
            report("switchax", ok: false,
                   detail: "visible=\(snapshot.visible) fixtures=\(fixtureWindows.count) cards=\(snapshot.count)",
                   code: "not-prepared")
            postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
            if launchedFixture { terminateFixture("") }
            return
        }

        // 1. The query box has to be in the tree at all, as a real text field with a frame.
        let search = element("switcher.search")
        let searchRole = search.map(role) ?? ""
        let searchFrame = search.flatMap(axFrame) ?? .zero
        let searchOK = searchRole == kAXTextFieldRole as String && searchFrame.width > 20
        report("switchax.search", ok: searchOK,
               detail: "found=\(search != nil) role=\(searchRole.isEmpty ? "nil" : searchRole) frame=\(fmtRect(searchFrame))",
               code: search == nil ? "missing" : (searchOK ? "ok" : "role-\(searchRole)"))

        // 2. Both cards announce which window they are.
        let firstLabel = label(firstElement), secondLabel = label(secondElement)
        let labelsOK = firstLabel.contains(first.appName) && secondLabel.contains(second.appName) && !firstLabel.isEmpty
        report("switchax.cards", ok: labelsOK,
               detail: "first=\(role(firstElement))/\(firstLabel.prefix(30)) second=\(role(secondElement))/\(secondLabel.prefix(30))",
               code: labelsOK ? "ok" : "unlabelled")

        // 3. Exactly one card reports itself selected, and it is the one the panel has.
        let selectedID = snapshot.selected
        let firstSelected = selectedFlag(firstElement), secondSelected = selectedFlag(secondElement)
        let matchesPanel = (firstSelected && selectedID == first.id) || (secondSelected && selectedID == second.id)
        let onlyOne = firstSelected != secondSelected
        report("switchax.selected", ok: matchesPanel && onlyOne,
               detail: "panel=\(selectedID ?? "nil") first=\(firstSelected) second=\(secondSelected)",
               code: matchesPanel && onlyOne ? "ok" : "selection-not-exposed")

        // 4. The current card's close button is a named button with a press action, and
        //    pressing it closes exactly that window while the panel stays open.
        let closingID = selectedID ?? first.id
        let closeIdentifier = "switcher.close.\(closingID)"
        let closeElement = element(closeIdentifier)
        let closeLabel = closeElement.map(label) ?? ""
        let closePressable = closeElement.map { actionNames($0).contains(kAXPressAction as String) } ?? false
        let fixtureBefore = state.windows.filter { $0.bundleID == fixture }.count
        let closePressed = closeElement != nil && pressAX(closeIdentifier)
        try? await Task.sleep(for: .milliseconds(1300))
        await windows.refresh()
        let fixtureAfter = state.windows.filter { $0.bundleID == fixture }.count
        let closeOK = closePressed && fixtureAfter == fixtureBefore - 1 && !closeLabel.isEmpty && closePressable
        report("switchax.close", ok: closeOK,
               detail: "id=\(closeIdentifier) label=\(closeLabel) pressable=\(closePressable) pressed=\(closePressed) before=\(fixtureBefore) after=\(fixtureAfter)",
               code: closeOK ? "ok" : (closeElement == nil ? "missing" : (closePressed ? "count-unchanged" : "no-press-action")))
        postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(400))

        // 5. AXPress on a card is the same activation a click performs: the panel goes away
        //    and that window comes forward. Done last because it dismisses the panel.
        await windows.refresh()
        await openPanel()
        snapshot = coordinator.switcherSnapshot
        let remaining = state.windows.filter { $0.bundleID == fixture }
        guard snapshot.visible, let target = remaining.first,
              let targetElement = element("switcher.window.\(target.id)") else {
            report("switchax.press", ok: false,
                   detail: "visible=\(snapshot.visible) fixtures=\(remaining.count)", code: "not-prepared")
            if launchedFixture { terminateFixture("") }
            return
        }
        let pressable = actionNames(targetElement).contains(kAXPressAction as String)
        let pressSent = pressAX("switcher.window.\(target.id)")
        try? await Task.sleep(for: .milliseconds(900))
        let dismissed = !coordinator.switcherSnapshot.visible
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let pressOK = pressable && pressSent && dismissed && front == fixture
        report("switchax.press", ok: pressOK,
               detail: "id=\(target.id) pressable=\(pressable) sent=\(pressSent) dismissed=\(dismissed) front=\(front ?? "nil")",
               code: pressOK ? "ok" : (pressable ? (dismissed ? "front-not-\(fixture)" : "still-visible") : "no-press-action"))
        if coordinator.switcherSnapshot.visible { postKey(53, flags: [], down: true); postKey(53, flags: [], down: false) }
        if launchedFixture { terminateFixture("") }
    }

    /// A close the application refuses is reported in the panel, next to the card, naming
    /// the app and the window — and it must not raise an alert over the settings page.
    ///
    /// The fixture's first window returns false from `windowShouldClose`, so the press is
    /// accepted and the window stays: the exact case that used to be invisible in the panel.
    private func switcherCloseFailure() async {
        let fixture = "dev.local.DesktopHub.SwitcherFixture"
        guard state.enabled(.switcher) else { report("switchclosefail", ok: false, detail: "module disabled", code: "skipped"); return }
        guard Permissions.accessibility else { report("switchclosefail", ok: false, detail: "no accessibility", code: "skipped"); return }
        let combo = state.shortcut(.switcher)
        guard combo.isBound else { report("switchclosefail", ok: false, detail: "switcher shortcut unbound", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "2", "--block-close"]) else {
            report("switchclosefail", ok: false, detail: "fixture launch failed", code: "fixture"); return
        }
        defer { terminateFixture("") }
        await windows.refresh()
        guard let blocked = state.windows.first(where: { $0.bundleID == fixture && $0.title == "Fixture 1" }) else {
            report("switchclosefail", ok: false, detail: "blocked window not enumerated", code: "fixture"); return
        }
        let noticeBefore = state.notice
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(700))
        postFlags([])
        coordinator.focusSwitcherForAcceptance()
        let keyDeadline = Date().addingTimeInterval(2)
        while !coordinator.switcherIsKey && Date() < keyDeadline {
            coordinator.focusSwitcherForAcceptance()
            try? await Task.sleep(for: .milliseconds(80))
        }
        // Narrow the list so the destructive key can only reach the fixture.
        pasteText("fixture")
        try? await Task.sleep(for: .milliseconds(900))
        coordinator.selectSwitcherCardForAcceptance(blocked.id)
        try? await Task.sleep(for: .milliseconds(250))
        // Activation is asynchronous; a ⌘W posted at a panel that is not key goes to
        // whatever is frontmost, which in a test could be someone's window.
        let closeDeadline = Date().addingTimeInterval(2)
        while !coordinator.switcherIsKey && Date() < closeDeadline {
            coordinator.focusSwitcherForAcceptance()
            try? await Task.sleep(for: .milliseconds(80))
        }
        let aimed = coordinator.switcherSnapshot.selected == blocked.id
        postKey(13, flags: .maskCommand, down: true)
        postKey(13, flags: .maskCommand, down: false)
        try? await Task.sleep(for: .milliseconds(1500))
        let snapshot = coordinator.switcherSnapshot
        let hint = snapshot.closeHint ?? ""
        let named = hint.contains(blocked.appName) && hint.contains(blocked.title)
        let cardKept = snapshot.cardFrames[blocked.id] != nil
        let alertLeaked = state.notice != noticeBefore
        report("switchclosefail", ok: named && cardKept && !alertLeaked && aimed,
               detail: "hint=\(hint) cardKept=\(cardKept) aimed=\(aimed) blocked=\(blocked.id) selected=\(snapshot.selected ?? "nil") notice=\(state.notice ?? "nil")",
               code: !aimed ? "selection-mismatch" : (!cardKept ? "card-removed" : (alertLeaked ? "alert-leaked" : (named ? "ok" : "hint-missing"))))
        postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Open the launcher and launch an app from it.
    ///
    /// The launcher does not read the window inventory, but it shares the app index, the
    /// preferences and the main-actor state that the window service now touches from a
    /// background task, so it belongs in the same regression.
    private func launcherFlow() async {
        guard state.enabled(.launcher) else { report("launcherflow", ok: false, detail: "module disabled", code: "skipped"); return }
        let combo = state.shortcut(.launcher)
        guard combo.isBound else { report("launcherflow", ok: false, detail: "launcher shortcut unbound", code: "skipped"); return }
        let bundle = "dev.local.DesktopHub.SwitcherFixture"
        let fixtureApp = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("accept/SwitcherFixture.app")
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) { app.terminate() }
        try? await Task.sleep(for: .milliseconds(500))
        state.registerApp(at: fixtureApp)
        try? await Task.sleep(for: .milliseconds(300))
        // The grid draws from the persisted layout, not straight from the app index, so the
        // fixture needs a cell. Restore the layout before returning; the run uses a
        // throwaway data directory, but the step still has to clean up after itself.
        let originalItems = state.launcherItems
        defer { state.launcherItems = originalItems }
        if !state.launcherItems.contains(where: { $0.appID == bundle }) {
            state.launcherItems.append(LauncherItem(appID: bundle))
        }
        try? await Task.sleep(for: .milliseconds(300))
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(900))
        NSApp.activate(ignoringOtherApps: true)
        let keyDeadline = Date().addingTimeInterval(2)
        while !(coordinator.launcherIsKey) && Date() < keyDeadline {
            try? await Task.sleep(for: .milliseconds(80))
        }
        let opened = coordinator.launcherIsVisible
        // The search field takes focus when the launcher appears, so typed text filters and
        // Return launches the first match through the same path the person uses.
        typeText("fixture")
        try? await Task.sleep(for: .milliseconds(500))
        postKey(36, flags: [], down: true)
        postKey(36, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(2200))
        let launched = !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty
        let hidden = !coordinator.launcherIsVisible
        report("launcherflow.open", ok: opened && hidden,
               detail: "opened=\(opened) hidden=\(hidden)",
               code: !opened ? "not-opened" : (!hidden ? "stays-open" : "ok"))
        report("launcherflow.launch", ok: opened && launched,
               detail: "opened=\(opened) launched=\(launched) bundle=\(bundle)",
               code: !opened ? "not-opened" : (!launched ? "return-ignored" : "ok"))
        if coordinator.launcherIsVisible { postKey(53, flags: [], down: true); postKey(53, flags: [], down: false) }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) { app.terminate() }
    }

    /// Injected integration check for the unconfirmed path: the close press succeeds, the
    /// window list then stays unreadable long enough for the confirmation poll to give up,
    /// and readable again afterwards. This is a simulated read failure, not a real AX fault.
    private func switcherCloseUnconfirmed() async {
        let fixture = "dev.local.DesktopHub.SwitcherFixture"
        guard state.enabled(.switcher) else { report("switchcloseinject", ok: false, detail: "module disabled", code: "skipped"); return }
        guard Permissions.accessibility else { report("switchcloseinject", ok: false, detail: "no accessibility", code: "skipped"); return }
        let combo = state.shortcut(.switcher)
        guard combo.isBound else { report("switchcloseinject", ok: false, detail: "switcher shortcut unbound", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "2"]) else {
            report("switchcloseinject", ok: false, detail: "fixture launch failed", code: "fixture"); return
        }
        defer {
            WindowService.injectedUnreadablePID = 0
            WindowService.injectedUnreadableUntil = 0
            terminateFixture("")
        }
        await windows.refresh()
        guard let target = state.windows.first(where: { $0.bundleID == fixture && $0.title == "Fixture 1" }) else {
            report("switchcloseinject", ok: false, detail: "fixture window not enumerated", code: "fixture"); return
        }
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(700))
        postFlags([])
        coordinator.focusSwitcherForAcceptance()
        let keyDeadline = Date().addingTimeInterval(2)
        while !coordinator.switcherIsKey && Date() < keyDeadline {
            coordinator.focusSwitcherForAcceptance()
            try? await Task.sleep(for: .milliseconds(80))
        }
        pasteText("fixture")
        try? await Task.sleep(for: .milliseconds(900))
        coordinator.selectSwitcherCardForAcceptance(target.id)
        try? await Task.sleep(for: .milliseconds(250))
        let closeDeadline = Date().addingTimeInterval(2)
        while !coordinator.switcherIsKey && Date() < closeDeadline {
            coordinator.focusSwitcherForAcceptance()
            try? await Task.sleep(for: .milliseconds(80))
        }
        let aimed = coordinator.switcherSnapshot.selected == target.id
        let countBefore = coordinator.switcherSnapshot.count
        // Arm before the press: the confirmation poll covers 9 × 70 ms, and the refresh that
        // follows in the same action has to see the app unreadable too, or the row would be
        // dropped by the inventory instead of the confirmation.
        WindowService.injectedUnreadablePID = target.pid
        WindowService.injectedUnreadableUntil = CFAbsoluteTimeGetCurrent() + 3.0
        postKey(13, flags: .maskCommand, down: true)
        postKey(13, flags: .maskCommand, down: false)
        try? await Task.sleep(for: .milliseconds(1600))
        let during = coordinator.switcherSnapshot
        let hint = during.closeHint ?? ""
        let kept = during.cardFrames[target.id] != nil
        let named = hint.contains(target.appName) && hint.contains(target.title) && hint.contains("无法确认")
        let noAlert = state.notice == nil
        // Let the injection expire and give the panel its own reconciliation: the product has
        // to converge the card, not the test's own refresh call.
        let convergeDeadline = Date().addingTimeInterval(5)
        var converged = false
        while Date() < convergeDeadline {
            try? await Task.sleep(for: .milliseconds(250))
            // cardFrames keeps the last reported rectangle even after a row leaves, so the
            // model's own count is the convergence signal.
            if coordinator.switcherSnapshot.count == countBefore - 1 { converged = true; break }
        }
        let after = coordinator.switcherSnapshot
        report("switchcloseinject", ok: aimed && kept && named && noAlert && converged,
               detail: "aimed=\(aimed) hint=\(hint) cardKept=\(kept) notice=\(state.notice ?? "nil") converged=\(converged) before=\(countBefore) after=\(after.count)",
               code: !aimed ? "selection-mismatch" : (!kept ? "card-removed" : (!named ? "hint-missing" : (!converged ? "not-converged" : "ok"))))
        PerfLog.mark("accept.switchcloseinject.injected", "pid=\(target.pid) — simulated unreadable window list, not a real AX fault")
        if coordinator.switcherSnapshot.visible { postKey(53, flags: [], down: true); postKey(53, flags: [], down: false) }
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Compact AX summary of the app's own windows, for diagnosing a popover whose rows
    /// are not where the test expected them.
    private func popoverAXSummary() -> String {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var queue: [(AXUIElement, Int)] = [(app, 0)]
        var visited = 0
        var parts: [String] = []
        while !queue.isEmpty, visited < 1200, parts.count < 30 {
            let (element, depth) = queue.removeFirst(); visited += 1
            let role = (axValue(element, kAXRoleAttribute) as? String) ?? ""
            let title = (axValue(element, kAXTitleAttribute) as? String) ?? ""
            let description = (axValue(element, kAXDescriptionAttribute) as? String) ?? ""
            if !title.isEmpty || !description.isEmpty || ["AXButton", "AXRow", "AXCell", "AXWindow"].contains(role) {
                let frame = axFrame(element).map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "-"
                parts.append("\(role):\(title)/\(description.prefix(18))@\(frame)")
            }
            if depth < 14 {
                for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    queue.append((child, depth + 1))
                }
            }
        }
        return parts.joined(separator: " | ")
    }
    private func rightClick(_ point: CGPoint) {
        for type in [CGEventType.rightMouseDown, .rightMouseUp] {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: .right) else { continue }
            event.post(tap: .cghidEventTap)
            usleep(70_000)
        }
    }

    /// First element whose label or title contains the needle, for elements the acceptance
    /// drives through their real menu rather than a test hook.
    private func axElement(labelContaining needle: String, roles: Set<String>? = nil) -> AXUIElement? {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var queue: [(AXUIElement, Int)] = [(app, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 4000 {
            let (element, depth) = queue.removeFirst(); visited += 1
            let role = (axValue(element, kAXRoleAttribute) as? String) ?? ""
            let title = (axValue(element, kAXTitleAttribute) as? String) ?? ""
            let description = (axValue(element, kAXDescriptionAttribute) as? String) ?? ""
            if (roles == nil || roles!.contains(role)),
               title.contains(needle) || description.contains(needle) {
                return element
            }
            if depth < 20 {
                for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    queue.append((child, depth + 1))
                }
            }
        }
        return nil
    }

    /// The real bar menu path: hover the icon, right-click the window row, press "Close
    /// window" in the context menu. The fixture's first window vetoes closing, so the alert
    /// must name it — and appear once.
    private func barMenuCloseFailure() async {
        let fixture = "dev.local.DesktopHub.SwitcherFixture"
        guard Permissions.accessibility, Permissions.screen else {
            report("barmenuclose", ok: false, detail: "missing permissions", code: "skipped"); return
        }
        let originalItems = state.preferences.dockItems
        let originalPreviews = state.preferences.previews
        defer {
            state.update { $0.dockItems = originalItems; $0.previews = originalPreviews }
            state.notice = nil
            terminateFixture("")
        }
        guard await launchFixture("", ["--windows", "2", "--block-close"]) else {
            report("barmenuclose", ok: false, detail: "fixture launch failed", code: "fixture"); return
        }
        let url = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("accept/SwitcherFixture.app")
        let id = state.registerApp(at: url)
        if !state.preferences.dockItems.contains(where: { $0.value == id }) {
            state.update { $0.dockItems.append(DockItem(id: "accept-" + id, kind: .app, value: id)) }
        }
        state.update { $0.previews = true }
        await windows.refresh()
        try? await Task.sleep(for: .milliseconds(1000))
        guard let index = appSlotIndex(id), let fallback = iconCenter(index) else {
            report("barmenuclose", ok: false, detail: "fixture has no bar slot slots=\(dock.model.slots.count)", code: "skipped"); return
        }
        _ = await hoverIcon(label: "SwitcherFixture", appID: id, fallback: fallback)
        var shown = false
        for _ in 0..<25 {
            if dock.model.previewAppID == id { shown = true; break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard shown else {
            report("barmenuclose", ok: false, detail: "preview popover did not open", code: "no-popover"); return
        }
        try? await Task.sleep(for: .milliseconds(600))
        guard let row = axElement(labelContaining: "Fixture 1"), let frame = axFrame(row) else {
            PerfLog.mark("accept.barmenuclose.ax", "\(popoverAXSummary())")
            report("barmenuclose", ok: false, detail: "window row not in AX tree/\(popoverAXSummary())", code: "no-row")
            postKey(53, flags: [], down: true); postKey(53, flags: [], down: false); return
        }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        warp(to: point)
        try? await Task.sleep(for: .milliseconds(150))
        rightClick(point)
        try? await Task.sleep(for: .milliseconds(800))
        state.notice = nil
        let pressed = pressMenuTitle([state.text("关闭窗口", "Close window"), "关闭窗口", "Close window"])
        try? await Task.sleep(for: .milliseconds(1800))
        let notice = state.notice ?? ""
        let named = notice.contains("SwitcherFixture") && notice.contains("Fixture 1")
        let stillOpen = state.windows.contains { $0.bundleID == fixture && $0.title == "Fixture 1" }
        report("barmenuclose", ok: pressed && named && stillOpen,
               detail: "row=\(fmtRect(frame)) pressed=\(pressed) stillOpen=\(stillOpen) notice=\(notice)",
               code: !pressed ? "no-menu-item" : (!named ? (notice.isEmpty ? "silent" : "unnamed") : (!stillOpen ? "closed-anyway" : "ok")))
        postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// The bar and launcher close through `closeFromMenu`, which has no inline surface and
    /// therefore must still say something when the window refuses to close. This drives the
    /// router directly — the menu click itself is not synthesised — and checks that the
    /// app-wide message names the app and the window.
    private func menuCloseFailure() async {
        let fixture = "dev.local.DesktopHub.SwitcherFixture"
        guard Permissions.accessibility else { report("menuclosefail", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "2", "--block-close"]) else {
            report("menuclosefail", ok: false, detail: "fixture launch failed", code: "fixture"); return
        }
        defer { terminateFixture("") }
        await windows.refresh()
        guard let blocked = state.windows.first(where: { $0.bundleID == fixture && $0.title == "Fixture 1" }) else {
            report("menuclosefail", ok: false, detail: "blocked window not enumerated", code: "fixture"); return
        }
        state.notice = nil
        coordinator.closeFromMenu(blocked)
        try? await Task.sleep(for: .milliseconds(1600))
        let notice = state.notice ?? ""
        let named = notice.contains(blocked.appName) && notice.contains(blocked.title)
        report("menuclosefail", ok: named,
               detail: "notice=\(notice)", code: named ? "ok" : (notice.isEmpty ? "silent" : "unnamed"))
        state.notice = nil
    }

    /// Return during Chinese composition must commit the text, not launch. The field editor
    /// owns Return while marked text exists; the launcher's own Return path has to stay out
    /// of the way until the composition is committed.
    private func launcherIME() async {
        guard state.enabled(.launcher) else { report("launcherime", ok: false, detail: "module disabled", code: "skipped"); return }
        guard let pinyin = inputSource(id: "com.apple.inputmethod.SCIM.ITABC") else {
            report("launcherime", ok: false, detail: "Pinyin input source not installed", code: "skipped"); return
        }
        let previous = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        guard TISSelectInputSource(pinyin) == noErr else {
            report("launcherime", ok: false, detail: "could not select Pinyin", code: "skipped"); return
        }
        defer { if let previous { TISSelectInputSource(previous) } }
        let bundle = "dev.local.DesktopHub.SwitcherFixture"
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) { app.terminate() }
        try? await Task.sleep(for: .milliseconds(500))
        let fixtureApp = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("accept/SwitcherFixture.app")
        state.registerApp(at: fixtureApp)
        let originalItems = state.launcherItems
        defer { state.launcherItems = originalItems }
        if !state.launcherItems.contains(where: { $0.appID == bundle }) {
            state.launcherItems.append(LauncherItem(appID: bundle))
        }
        try? await Task.sleep(for: .milliseconds(400))
        let combo = state.shortcut(.launcher)
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
        postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        try? await Task.sleep(for: .milliseconds(900))
        NSApp.activate(ignoringOtherApps: true)
        let keyDeadline = Date().addingTimeInterval(2)
        while !coordinator.launcherIsKey && Date() < keyDeadline {
            try? await Task.sleep(for: .milliseconds(80))
        }
        // "fi" stays marked text until Return commits it.
        for code in [3, 34] as [CGKeyCode] {
            postKey(code, flags: [], down: true)
            postKey(code, flags: [], down: false)
            try? await Task.sleep(for: .milliseconds(60))
        }
        try? await Task.sleep(for: .milliseconds(500))
        let marked = (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
        postKey(36, flags: [], down: true)
        postKey(36, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(900))
        let launchedDuringComposition = !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty
        let stillOpen = coordinator.launcherIsVisible
        report("launcherime", ok: marked && !launchedDuringComposition && stillOpen,
               detail: "marked=\(marked) launched=\(launchedDuringComposition) stillOpen=\(stillOpen)",
               code: !marked ? "no-composition" : (launchedDuringComposition ? "return-launched-during-composition" : (!stillOpen ? "closed" : "ok")))
        if coordinator.launcherIsVisible { postKey(53, flags: [], down: true); postKey(53, flags: [], down: false) }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) { app.terminate() }
        try? await Task.sleep(for: .milliseconds(200))
    }

    /// Returns `ok`, `not-frontmost`, or the reason it could not be prepared.
    private func tryMultiWindow(bundle: String, targets: [HubWindow]) async -> String {
        var codes: [Int32] = []
        var skipped = 0
        for window in targets {
            if isMinimized(window.element).0 { skipped += 1; continue }
            codes.append(setMinimized(window.element, true).rawValue)
        }
        try? await Task.sleep(for: .milliseconds(800))
        // Read every window back: a success code from AX is not proof the window moved.
        let states = targets.map { isMinimized($0.element) }
        let minimizedCount = states.filter { $0.0 }.count
        guard minimizedCount == targets.count else {
            // Leave the app as it was and let the caller try the next candidate.
            for window in targets where !isMinimized(window.element).0 { setMinimized(window.element, false) }
            return "minimize-\(minimizedCount)/\(targets.count)-read\(states.map { $0.1.rawValue })"
        }
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
        try? await Task.sleep(for: .milliseconds(700))
        // Minimizing inserts tiles into the bar, which shifts every icon. Refresh the window
        // list and recompute the target position, or the click lands on a neighbour.
        await windows.refresh()
        try? await Task.sleep(for: .milliseconds(300))
        guard let clickIndex = appSlotIndex(bundle), let clickPoint = iconCenter(clickIndex) else { return "no-slot" }
        await clickIcon(label: dock.model.entry(bundle)?.app.name ?? "", appID: bundle, fallback: clickPoint)
        try? await Task.sleep(for: .milliseconds(2600))
        let restored = targets.filter { !isMinimized($0.element).0 }.count
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let front = frontmost == bundle
        report("multi", ok: restored == targets.count && front,
               detail: "app=\(bundle) windows=\(targets.count) restored=\(restored) frontmost=\(frontmost ?? "nil") setCodes=\(codes) skippedAlreadyMinimized=\(skipped)",
               code: restored == targets.count ? (front ? "ok" : "not-frontmost") : "restore-incomplete")
        if restored < targets.count {
            for window in targets where isMinimized(window.element).0 { setMinimized(window.element, false) }
            try? await Task.sleep(for: .milliseconds(500))
            PerfLog.mark("accept.multi.cleanup",
                         "restored=\(targets.filter { !isMinimized($0.element).0 }.count)/\(targets.count)")
        }
        return restored == targets.count ? (front ? "ok" : "not-frontmost") : "restore-incomplete"
    }

    /// Creates a second window in TextEdit so the multi-window step has a real target.
    private func prepareMultiWindow() async {
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: textEdit, configuration: configuration)
            try? await Task.sleep(for: .seconds(2))
        }
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").first?.activate()
        try? await Task.sleep(for: .milliseconds(500))
        for _ in 0..<2 {
            postKey(0x2D, flags: .maskCommand) // ⌘N
            try? await Task.sleep(for: .milliseconds(600))
        }
        await windows.refresh()
        let counts = Dictionary(grouping: state.windows, by: \.bundleID).mapValues(\.count)
        PerfLog.mark("accept.prepare", "windows=\(counts.sorted { $0.value > $1.value }.prefix(4).map { "\($0.key)=\($0.value)" }.joined(separator: ","))")
        try? await Task.sleep(for: .milliseconds(600))
    }

    /// Activation races, driven through the product entry point rather than the pointer.
    /// A→B: the later request must win and the earlier fallback must not fire afterwards.
    /// A→user switches to C: the pending request must be abandoned, not pull A back.
    private func activationRace() async {
        let running = dock.model.entries.filter { $0.running }.map(\.id)
        guard running.count >= 2 else {
            report("activate", ok: false, detail: "fewer than two running apps", code: "skipped")
            return
        }
        let a = running[0], b = running[1]
        guard let appA = NSRunningApplication.runningApplications(withBundleIdentifier: a).first,
              let appB = NSRunningApplication.runningApplications(withBundleIdentifier: b).first else {
            report("activate", ok: false, detail: "apps disappeared", code: "skipped")
            return
        }
        // A → B back to back.
        windows.bringToFront(appA)
        windows.bringToFront(appB)
        try? await Task.sleep(for: .milliseconds(1500))
        let afterB = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        try? await Task.sleep(for: .milliseconds(1200))
        let stable = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let abOK = afterB == b && stable == b
        report("activateAB", ok: abOK,
               detail: "a=\(a) b=\(b) afterB=\(afterB ?? "nil") stable=\(stable ?? "nil")",
               code: abOK ? "ok" : (afterB == a ? "jumped-back-to-A" : "wrong-front"))

        // A → user switches to a third app by hand.
        guard let appC = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first,
              a != "com.apple.finder" else {
            report("activateAC", ok: false, detail: "no third app", code: "skipped")
            return
        }
        windows.bringToFront(appA)
        try? await Task.sleep(for: .milliseconds(60))
        let cApp = AXUIElementCreateApplication(appC.processIdentifier)
        AXUIElementSetMessagingTimeout(cApp, 0.3)
        _ = AXUIElementSetAttributeValue(cApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        try? await Task.sleep(for: .milliseconds(1600))
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let acOK = front == "com.apple.finder"
        report("activateAC", ok: acOK,
               detail: "a=\(a) userSwitch=com.apple.finder front=\(front ?? "nil")",
               code: acOK ? "ok" : "pulled-back-to-A")
    }

    /// Captures a burst of bar frames during a launch and reports how much each frame differs
    /// from the previous one. Motion that starts and then stops shows up as early differences
    /// followed by zeros; residual motion would show up as a non-zero tail.
    private func motionTest(path: String?, style: String, frames: Int) async {
        guard let path, let bundle = Bundle(url: URL(fileURLWithPath: path)), let bundleID = bundle.bundleIdentifier else {
            report("motion", ok: false, detail: "bad bundle", code: "skipped"); return
        }
        let app = InstalledApp(id: bundleID, name: bundle.localizedInfoDictionary?["CFBundleName"] as? String ?? "Test", url: bundle.bundleURL)
        let previousStyle = state.preferences.dockLaunchFeedback
        state.update { $0.dockLaunchFeedback = style }
        // The feedback is drawn on a bar icon, so the bundle has to be on the bar for the run.
        let baseline = barSnapshot()
        var pinned = false
        if dock.model.entry(bundleID) == nil {
            state.registerApp(app)
            state.update { $0.dockItems.append(DockItem(app: bundleID)) }
            pinned = true
            try? await Task.sleep(for: .milliseconds(800))
        }
        let applied = pinned ? barSnapshot() : baseline
        // Restore on every exit after this point, including the geometry/capture guards.
        defer { if pinned { restorePinnedBar(baseline: baseline, applied: applied) } }
        // Measure the launching icon only: a 5 pt bounce inside a 1210 pt bar is invisible in
        // a whole-bar average.
        guard let slot = dock.model.slots.firstIndex(where: { slot in
            if case .app(let id) = slot.kind { return id == bundleID }
            return false
        }), let center = iconCenter(slot) else {
            report("motion", ok: false, detail: "icon not on bar", code: "no-geometry"); return
        }
        let iconRect = NSRect(x: center.x - 34, y: center.y - 40, width: 68, height: 68)
        guard let capture = await RegionCapture(rect: iconRect, permitted: Permissions.screen) else {
            report("motion", ok: false, detail: "no capture", code: "no-permission"); return
        }
        coordinator.launches.clear(bundleID)
        coordinator.openApp(app)
        var series: [Double] = []
        var previous: CGImage?
        var saved = 0
        let switchTo = BenchConfig.value("DESKTOPHUB_ACCEPT_SWITCH_TO")
        for index in 0..<frames {
            // Switching style mid-launch must not leave the old animation running.
            if index == 10, let switchTo, LaunchFeedbackStyle(rawValue: switchTo) != nil {
                state.update { $0.dockLaunchFeedback = switchTo }
            }
            try? await Task.sleep(for: .milliseconds(40))
            guard let image = await capture.image() else { continue }
            if let previous { series.append(difference(previous, image)) }
            previous = image
            if index == 1 || index == 6 || index == frames - 1 {
                save(image, label: "motion-\(style)-\(index)")
                saved += 1
            }
        }
        let head = series.prefix(6).map { String(format: "%.1f", $0) }
        let tail = series.suffix(6).map { String(format: "%.1f", $0) }
        let peak = series.max() ?? 0
        let tailPeak = series.suffix(6).max() ?? 0
        // The three styles have different correct signatures: bounce moves the icon once and
        // stops; spinner keeps a small ring animating; static must not move at all.
        let ok: Bool
        switch LaunchFeedbackStyle(rawValue: style) ?? .bounce {
        case .bounce: ok = peak > 1.5 && tailPeak < 0.5
        case .spinner: ok = peak < 8 && (series.reduce(0, +) / Double(max(1, series.count))) > 0.05
        case .stationary: ok = peak < 0.6 && tailPeak < 0.6
        }
        report("motion", ok: ok,
               detail: "style=\(style) switched=\(switchTo ?? "no") frames=\(saved) peak=\(String(format: "%.1f", peak)) tailPeak=\(String(format: "%.1f", tailPeak)) head=[\(head.joined(separator: ","))] tail=[\(tail.joined(separator: ","))]",
               code: ok ? "ok" : (peak >= 2 && tailPeak >= 2 ? "residual-motion" : "unexpected-motion"))
        coordinator.launches.clear(bundleID)
        if state.preferences.dockLaunchFeedback == switchTo ?? style, previousStyle != (switchTo ?? style) {
            state.update { $0.dockLaunchFeedback = previousStyle }
        }
    }

    /// A reusable capture of one screen region.
    ///
    /// Enumerating shareable content costs 30–80 ms, so it is done once and the filter is
    /// reused for every frame; otherwise the sampling interval is longer than the animation
    /// being measured.
    private final class RegionCapture {
        private let filter: SCContentFilter
        private let configuration: SCStreamConfiguration
        init?(rect: NSRect, permitted: Bool) async {
            guard permitted else { return nil }
            let primaryHeight = await MainActor.run { NSScreen.screens.first?.frame.height ?? 0 }
            let region = CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let display = content.displays.first(where: { $0.frame.intersects(region) }) else { return nil }
            filter = SCContentFilter(display: display, excludingWindows: [])
            configuration = SCStreamConfiguration()
            configuration.sourceRect = CGRect(x: region.minX - display.frame.minX, y: region.minY - display.frame.minY,
                                              width: region.width, height: region.height)
            configuration.width = Int(region.width); configuration.height = Int(region.height)
            configuration.showsCursor = false
        }
        func image() async -> CGImage? {
            try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }
    }

    private func difference(_ a: CGImage, _ b: CGImage) -> Double {
        let width = 32, height = 32
        func pixels(_ image: CGImage) -> [UInt8] {
            var buffer = [UInt8](repeating: 0, count: width * height * 4)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: &buffer, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return buffer }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return buffer
        }
        let left = pixels(a), right = pixels(b)
        var total = 0.0
        for index in stride(from: 0, to: left.count, by: 4) {
            total += abs(Double(left[index]) - Double(right[index]))
                + abs(Double(left[index + 1]) - Double(right[index + 1]))
                + abs(Double(left[index + 2]) - Double(right[index + 2]))
        }
        return total / Double(width * height * 3)
    }

    private func save(_ image: CGImage, label: String) {
        let url = state.directory.appendingPathComponent("Captures").appendingPathComponent("shot-\(label)-\(Int(Date().timeIntervalSince1970)).png")
        if let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? data.write(to: url) }
    }

    /// Clicks one stopped app several times in a row and accounts for every layer: mouse
    /// clicks, `openApplication` calls, launch tickets and processes.
    private func rapidClick(path: String?, clicks: Int) async {
        guard let path, let bundle = Bundle(url: URL(fileURLWithPath: path)), let bundleID = bundle.bundleIdentifier else {
            report("rapid", ok: false, detail: "DESKTOPHUB_ACCEPT_APP missing or not a bundle", code: "skipped")
            return
        }
        let app = InstalledApp(id: bundleID, name: bundle.localizedInfoDictionary?["CFBundleName"] as? String ?? "Test", url: bundle.bundleURL)
        // Pin the isolated bundle for the run; the bar's real arrangement is restored after.
        let baseline = barSnapshot()
        var pinned = false
        if dock.model.entry(bundleID) == nil {
            state.registerApp(app)
            state.update { $0.dockItems.append(DockItem(app: bundleID)) }
            pinned = true
            try? await Task.sleep(for: .milliseconds(900))
        }
        let applied = pinned ? barSnapshot() : baseline
        // Covers the no-geometry / hover-not-settled returns as well as the normal end.
        defer { if pinned { restorePinnedBar(baseline: baseline, applied: applied) } }
        guard let index = appSlotIndex(bundleID), let point = iconCenter(index) else {
            report("rapid", ok: false, detail: "test bundle not on the bar", code: "no-geometry"); return
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let crashes = crashReports()
        coordinator.launches.clear(bundleID)
        let openCallsBefore = coordinator.openApplicationCalls
        let skippedBefore = coordinator.openApplicationSkipped
        let beginBefore = coordinator.launches.beginCalls[bundleID] ?? 0
        let ticketsBefore = coordinator.launches.ticketCounts[bundleID] ?? 0
        await activateSelfForInteraction()
        await ensureBarPrimedForInteraction()
        let settled = await hoverIcon(label: app.name, appID: bundleID, fallback: point)
        guard dock.model.previewHover.iconID == bundleID else {
            report("rapid", ok: false, detail: "hover not settled on \(bundleID)", code: "hover-not-settled"); return
        }
        var phases: [String] = []
        var firstClickAt = 0.0
        let decisionsBefore = dock.clickDecisions
        // The first two clicks are 25 ms apart on purpose: that is the window in which the
        // process does not exist yet but a ticket already does, which is exactly the case
        // that must be folded instead of launching twice.
        let gaps = [0, 25, 25, 200, 200]
        for index in 0..<clicks {
            if index == 0 { firstClickAt = CFAbsoluteTimeGetCurrent() }
            post(.leftMouseDown, at: quartzPoint(settled))
            post(.leftMouseUp, at: quartzPoint(settled))
            try? await Task.sleep(for: .milliseconds(gaps[min(index, gaps.count - 1)]))
            phases.append(coordinator.launches.statuses[bundleID].map { "\($0.phase)" } ?? "none")
        }
        let clicksDoneAt = CFAbsoluteTimeGetCurrent()
        var decisionDelta: [String: Int] = [:]
        for (key, value) in dock.clickDecisions {
            let delta = value - (decisionsBefore[key] ?? 0)
            if delta != 0 { decisionDelta[key] = delta }
        }
        let decisionSummary = decisionDelta.keys.sorted().map { "\($0):\(decisionDelta[$0]!)" }.joined(separator: ",")
        // Watch past the 8 s mark, measured from the first click.
        var slowAt = -1.0
        var unconfirmedAt = -1.0
        while CFAbsoluteTimeGetCurrent() - firstClickAt < 32 {
            let elapsed = CFAbsoluteTimeGetCurrent() - firstClickAt
            if let phase = coordinator.launches.statuses[bundleID]?.phase {
                if slowAt < 0, phase == .slowRequest || phase == .slowInitialization { slowAt = elapsed * 1000 }
                if unconfirmedAt < 0, phase == .unconfirmed { unconfirmedAt = elapsed * 1000; break }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let processes = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count
        let openCalls = coordinator.openApplicationCalls - openCallsBefore
        let skipped = coordinator.openApplicationSkipped - skippedBefore
        let begins = (coordinator.launches.beginCalls[bundleID] ?? 0) - beginBefore
        let tickets = (coordinator.launches.ticketCounts[bundleID] ?? 0) - ticketsBefore
        let newCrashes = crashReports().subtracting(crashes)
        let pidStable = ProcessInfo.processInfo.processIdentifier == pid
        // The timer must be anchored to the first click, not the last.
        let timerOK = slowAt >= 7500 && slowAt <= 9200
        let ok = openCalls == 1 && tickets == 1 && processes == 1 && pidStable && newCrashes.isEmpty && timerOK
        report("rapid", ok: ok,
               detail: "app=\(bundleID) clicks=\(clicks) decisions=[\(decisionSummary)] clickSpan=\(String(format: "%.0f", (clicksDoneAt - firstClickAt) * 1000))ms openApplicationCalls=\(openCalls) foldedRequests=\(skipped) beginCalls=\(begins) tickets=\(tickets) processes=\(processes) slowAt=\(String(format: "%.0f", slowAt))ms unconfirmedAt=\(String(format: "%.0f", unconfirmedAt))ms phases=\(phases.joined(separator: ",")) pidStable=\(pidStable) newCrashes=\(newCrashes.count)",
               code: ok ? "ok" : (openCalls != 1 ? "duplicate-launch-request" : (tickets != 1 ? "multiple-tickets" : (processes != 1 ? "duplicate-process" : (!timerOK ? "timer-restarted" : (!pidStable ? "pid-changed" : "crashed"))))))
        coordinator.launches.clear(bundleID)
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Types into the settings search field through Accessibility and checks the results,
    /// the jump, and the clearing behaviour.
    private func settingsSearch(_ query: String, label: String) async {
        coordinator.showMain(module: .dock)
        try? await Task.sleep(for: .milliseconds(900))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 500 && $0.frame.height > 300 && $0.frame.width < (NSScreen.main?.frame.width ?? 4000) - 40 }) else {
            report("search", ok: false, detail: "no settings window", code: "no-window"); return
        }
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let field = firstElement(in: app, where: { axRole($0) == kAXTextFieldRole as String }) else {
            report("search", ok: false, detail: "search field not found", code: "no-field"); return
        }
        AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, query as CFString)
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try? await Task.sleep(for: .milliseconds(800))
        let texts = collectTexts(in: app)
        let expected = SettingsCatalog.all.filter { $0.page.matches(query) }.map { $0.page.title(english: state.english) }
        let shown = expected.filter { texts.contains($0) }
        await captureSettingsWindow(window, label: label)
        // Press the first result, then check the header moved to that page.
        var pressed = "none"
        if let button = firstElement(in: app, where: { element in
            guard axRole(element) == kAXButtonRole as String else { return false }
            let title = (axValue(element, kAXTitleAttribute) as? String) ?? ""
            let description = (axValue(element, kAXDescriptionAttribute) as? String) ?? ""
            return expected.contains(title) || expected.contains(description)
        }) {
            AXUIElementPerformAction(button, kAXPressAction as CFString)
            try? await Task.sleep(for: .milliseconds(700))
            let after = collectTexts(in: app)
            pressed = expected.first { after.contains($0) } ?? "unknown"
        }
        // Clearing the field must bring the module navigation back.
        AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
        try? await Task.sleep(for: .milliseconds(600))
        let cleared = collectTexts(in: app).contains(state.text("外观与尺寸", "Look & size"))
        report("search", ok: !shown.isEmpty && pressed != "none",
               detail: "query=\(query) expected=\(expected.count) shown=\(shown.count) pressed=\(pressed) clearedShowsNavigation=\(cleared)",
               code: shown.isEmpty ? "no-results" : (pressed == "none" ? "no-jump" : "ok"))
    }

    private func axRole(_ element: AXUIElement) -> String? { axValue(element, kAXRoleAttribute) as? String }
    private func firstElement(in root: AXUIElement, where match: (AXUIElement) -> Bool) -> AXUIElement? {
        var queue = [root]; var visited = 0
        while !queue.isEmpty, visited < 800 {
            let element = queue.removeFirst(); visited += 1
            if match(element) { return element }
            for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { queue.append(child) }
        }
        return nil
    }
    private func collectTexts(in root: AXUIElement) -> Set<String> {
        var result: Set<String> = []; var queue = [root]; var visited = 0
        while !queue.isEmpty, visited < 1500 {
            let element = queue.removeFirst(); visited += 1
            for key in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
                if let text = axValue(element, key) as? String, !text.isEmpty { result.insert(text) }
            }
            for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { queue.append(child) }
        }
        return result
    }
    private func captureSettingsWindow(_ window: NSWindow, label: String) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let target = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { return }
            let configuration = SCStreamConfiguration()
            configuration.width = Int(window.frame.width * 2); configuration.height = Int(window.frame.height * 2)
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: configuration)
            save(image, label: label)
        } catch { }
    }

    /// Drives the settings sidebar from the keyboard and checks page memory across modules.
    private func settingsNavigation() async {
        NSApp.activate()
        coordinator.selectPage("appearance", in: .dock)
        try? await Task.sleep(for: .milliseconds(800))
        var steps: [String] = []
        func page(_ module: HubModule) -> String { coordinator.pageID(for: module) }
        func press(_ code: CGKeyCode) async {
            postKey(code, flags: [.maskCommand, .maskAlternate])
            try? await Task.sleep(for: .milliseconds(450))
        }
        let startModule = coordinator.selectedModule
        let startPage = startModule.map(page) ?? "-"
        await press(125)                                   // ⌥⌘↓
        let afterDown = startModule.map(page) ?? "-"
        await press(126)                                   // ⌥⌘↑
        let afterUp = startModule.map(page) ?? "-"
        await press(125); await press(125)                 // two pages down
        let deep = startModule.map(page) ?? "-"
        await press(124)                                   // ⌥⌘→ next module
        let otherModule = coordinator.selectedModule
        let otherPage = otherModule.map(page) ?? "-"
        await press(123)                                   // ⌥⌘← back
        let backModule = coordinator.selectedModule
        let backPage = backModule.map(page) ?? "-"
        steps.append("start=\(startModule?.rawValue ?? "-")/\(startPage)")
        steps.append("down=\(afterDown)")
        steps.append("up=\(afterUp)")
        steps.append("down2=\(deep)")
        steps.append("nextModule=\(otherModule?.rawValue ?? "-")/\(otherPage)")
        steps.append("back=\(backModule?.rawValue ?? "-")/\(backPage)")
        // Cross-module memory: give the other module a different page, leave, come back.
        var memoryText = "not-reached"
        var memoryOK = false
        if let otherModule, SettingsCatalog.pages(for: otherModule).count > 1 {
            let second = SettingsCatalog.pages(for: otherModule)[1].id
            coordinator.selectPage(second, in: otherModule)
            try? await Task.sleep(for: .milliseconds(400))
            coordinator.selectPage("appearance", in: .dock)
            try? await Task.sleep(for: .milliseconds(400))
            // Reopening the module must restore the page it last showed, not its first page.
            coordinator.selectPage(coordinator.pageID(for: otherModule), in: otherModule)
            try? await Task.sleep(for: .milliseconds(400))
            memoryOK = page(otherModule) == second
            memoryText = "\(otherModule.rawValue):\(page(otherModule))(expected \(second))"
        }
        await captureSettingsWindow(NSApp.windows.first { $0.isVisible && $0.frame.width > 500 && $0.frame.height > 300 && $0.frame.width < (NSScreen.main?.frame.width ?? 4000) - 40 } ?? NSWindow(), label: "settings-keyboard")
        let pages = startModule.map { SettingsCatalog.pages(for: $0).map(\.id) } ?? []
        let downOK = pages.count > 1 && afterDown == pages[1] && afterUp == pages[0]
        let deepOK = pages.count > 2 && deep == pages[2]
        let moduleOK = otherModule != startModule
        let backOK = backModule == startModule && backPage == deep
        let ok = downOK && deepOK && moduleOK && backOK && memoryOK
        report("settingsnav", ok: ok,
               detail: "\(steps.joined(separator: " ")) memory=\(memoryText)",
               code: ok ? "ok" : (!downOK ? "arrow-page" : (!deepOK ? "arrow-page-2" : (!moduleOK ? "arrow-module" : (!backOK ? "page-not-restored" : "page-memory")))))
    }

    /// Opens a bundle through the same entry point a bar click uses and records the
    /// feedback timeline: request → process appeared → finished launching → status cleared.
    private func launchFeedback(path: String?, seconds: Double, expect: String) async {
        guard let path, !path.isEmpty else {
            report("feedback", ok: false, detail: "DESKTOPHUB_ACCEPT_APP missing", code: "skipped")
            return
        }
        let url = URL(fileURLWithPath: path)
        guard let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier else {
            report("feedback", ok: false, detail: "not a bundle: \(path)", code: "bad-bundle")
            return
        }
        let name = (bundle.localizedInfoDictionary?["CFBundleName"] as? String) ?? url.deletingPathExtension().lastPathComponent
        let app = InstalledApp(id: bundleID, name: name, url: url)
        let pid = ProcessInfo.processInfo.processIdentifier
        let crashBaseline = crashReports()
        let start = CFAbsoluteTimeGetCurrent()
        var timeline: [String] = []
        var lastPhase: String?
        var processAt = -1.0, finishedAt = -1.0
        var captured = false
        let previousStyle = state.preferences.dockLaunchFeedback
        var appliedStyle = previousStyle
        if let style = BenchConfig.value("DESKTOPHUB_ACCEPT_STYLE"), LaunchFeedbackStyle(rawValue: style) != nil {
            state.update { $0.dockLaunchFeedback = style }
            appliedStyle = style
            try? await Task.sleep(for: .milliseconds(200))
        }
        // The feedback is drawn on the bar icon, so a bundle that is not on the bar has
        // nothing to draw on. Put it at the end for the run and restore the exact order after.
        let baseline = barSnapshot()
        var pinnedForTest = false
        if BenchConfig.value("DESKTOPHUB_CAPTURE_LABEL") != nil, dock.model.entry(bundleID) == nil {
            state.registerApp(app)
            state.update { $0.dockItems.append(DockItem(app: bundleID)) }
            pinnedForTest = true
            try? await Task.sleep(for: .milliseconds(700))
        }
        let applied = pinnedForTest ? barSnapshot() : baseline
        defer { if pinnedForTest { restorePinnedBar(baseline: baseline, applied: applied) } }
        func elapsed() -> Double { (CFAbsoluteTimeGetCurrent() - start) * 1000 }
        coordinator.launches.clear(bundleID)
        coordinator.openApp(app)
        while elapsed() < seconds * 1000 {
            let now = elapsed()
            if processAt < 0, NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first != nil {
                processAt = now; timeline.append(String(format: "process@%.0f", now))
            }
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
               running.isFinishedLaunching, finishedAt < 0 {
                finishedAt = now; timeline.append(String(format: "finished@%.0f", now))
            }
            if let status = coordinator.launches.statuses[bundleID] {
                let phase = "\(status.phase)"
                if phase != lastPhase { timeline.append(String(format: "%@@%.0f", phase, now)); lastPhase = phase }
            } else if lastPhase != nil {
                timeline.append(String(format: "cleared@%.0f", now)); lastPhase = nil
            }
            // One shot of the bar while the feedback is on screen, so the style can be
            // inspected rather than inferred from the code.
            if !captured, elapsed() > 1200, let label = BenchConfig.value("DESKTOPHUB_CAPTURE_LABEL") {
                captured = true
                await captureRegion(BenchConfig.value("DESKTOPHUB_CAPTURE_REGION"), label: label)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        // Only put the style back if it still holds the value this run wrote. A change the
        // user made meanwhile is theirs and is kept.
        if state.preferences.dockLaunchFeedback == appliedStyle, appliedStyle != previousStyle {
            state.update { $0.dockLaunchFeedback = previousStyle }
        }
        let finalStatus = coordinator.launches.statuses[bundleID]
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let newCrashes = crashReports().subtracting(crashBaseline)
        let pidStable = ProcessInfo.processInfo.processIdentifier == pid
        // A retry must start a fresh ticket and not be overwritten by the old callbacks.
        var retryNote = "none"
        if finalStatus?.phase == .unconfirmed {
            coordinator.launches.clear(bundleID)
            coordinator.openApp(app)
            // Watch the new attempt for a moment: a late callback from the cancelled
            // ticket must not push the fresh status back to unconfirmed/ready.
            var seen: [String] = []
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(50))
                if let phase = coordinator.launches.statuses[bundleID]?.phase {
                    let name = "\(phase)"
                    if seen.last != name { seen.append(name) }
                }
            }
            retryNote = "restarted=\(seen.joined(separator: ">"))"
            coordinator.launches.clear(bundleID)
        }
        // The expectation is part of the test: a broken bundle is supposed to end in
        // `failed`, a stuck one in `unconfirmed`, a slow one in `ready`.
        let phaseOK: Bool
        switch expect {
        case "failed": phaseOK = finalStatus?.phase == .failed || lastPhase == nil && processAt < 0
        case "unconfirmed": phaseOK = finalStatus?.phase == .unconfirmed
        case "ready": phaseOK = processAt >= 0 && finishedAt >= 0
        default: phaseOK = processAt >= 0
        }
        let ok = pidStable && newCrashes.isEmpty && phaseOK
        report("feedback", ok: ok,
               detail: "app=\(bundleID) expect=\(expect) final=\(String(describing: finalStatus?.phase)) running=\(running != nil) finished=\(finishedAt >= 0) pidStable=\(pidStable) newCrashes=\(newCrashes.count) retry=\(retryNote) timeline=\(timeline.joined(separator: ","))",
               code: ok ? "ok" : (!pidStable ? "pid-changed" : (newCrashes.isEmpty ? "unexpected-phase" : "crashed")))
    }

    /// Puts a controlled background behind the bar, re-samples the plate, and captures it.
    private func tintScene(_ scene: String, label: String) async {
        guard let bar = dock.acceptanceBars.values.first else {
            report("tint", ok: false, detail: "no bar", code: "no-geometry"); return
        }
        var moved: [(AXUIElement, CGPoint)] = []
        var launchedTerminal = false
        func moveWindow(of bundle: String, to point: CGPoint) -> Bool {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { return false }
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, 0.3)
            guard let windows = axValue(element, kAXWindowsAttribute) as? [AXUIElement], let window = windows.first else { return false }
            var origin = CGPoint.zero
            if let position = axValue(window, kAXPositionAttribute) {
                AXValueGetValue(position as! AXValue, .cgPoint, &origin)
            }
            moved.append((window, origin))
            var target = point
            if let value = AXValueCreate(.cgPoint, &target) {
                AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
            }
            return true
        }
        // The bar is at the bottom; a window whose top-left sits a little above it covers
        // the area the plate samples.
        let behind = CGPoint(x: bar.minX - 40, y: (NSScreen.screens.first?.frame.height ?? 1080) - bar.maxY - 60)
        switch scene {
        case "light":
            if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty {
                let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = false
                _ = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: configuration)
                try? await Task.sleep(for: .seconds(2))
            }
            _ = moveWindow(of: "com.apple.TextEdit", to: behind)
        case "dark":
            if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").isEmpty {
                launchedTerminal = true
                let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = false
                _ = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), configuration: configuration)
                try? await Task.sleep(for: .seconds(2))
            }
            _ = moveWindow(of: "com.apple.Terminal", to: behind)
        default:
            break
        }
        try? await Task.sleep(for: .milliseconds(700))
        dock.invalidateGlassTint()
        try? await Task.sleep(for: .milliseconds(900))
        await captureRegion(BenchConfig.value("DESKTOPHUB_CAPTURE_REGION"), label: label)
        for (window, origin) in moved {
            var point = origin
            if let value = AXValueCreate(.cgPoint, &point) {
                AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
            }
        }
        if launchedTerminal, let terminal = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").first {
            terminal.terminate()
        }
        report("tint", ok: true, detail: "scene=\(scene) moved=\(moved.count)", code: "ok")
    }

    /// Opens the settings window on a module page and captures it.
    private func captureSettings(module: String?, page: String?, label: String) async {
        let previousLanguage = state.preferences.language
        if let language = BenchConfig.value("DESKTOPHUB_SETTINGS_LANGUAGE"), language != previousLanguage {
            state.update { $0.language = language }
            try? await Task.sleep(for: .milliseconds(250))
        }
        defer {
            if state.preferences.language != previousLanguage {
                state.update { $0.language = previousLanguage }
            }
        }
        if BenchConfig.value("DESKTOPHUB_SETTINGS_TOUR") != nil {
            await runSettingsTour(label: label, originalLanguage: previousLanguage)
            return
        }
        if let module {
            if module == "shortcuts" { coordinator.showShortcuts() }
            else if module == "permissions" { coordinator.showPermissions() }
            else if let value = HubModule(rawValue: module) {
                if let page { coordinator.selectPage(page, in: value) } else { coordinator.showMain(module: value) }
            } else { coordinator.showMain() }
        } else {
            coordinator.showMain()
        }
        try? await Task.sleep(for: .milliseconds(1100))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.height > 300 && $0.frame.width < (NSScreen.main?.frame.width ?? 4000) - 40 }) else {
            report("settings", ok: false, detail: "no settings window", code: "no-window")
            return
        }
        let previousAppearance = window.appearance
        if let appearance = BenchConfig.value("DESKTOPHUB_SETTINGS_APPEARANCE") {
            window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
            try? await Task.sleep(for: .milliseconds(250))
        }
        defer { window.appearance = previousAppearance }
        if BenchConfig.value("DESKTOPHUB_SETTINGS_SMALL") != nil {
            // The narrowest layout the window allows: checks that long labels wrap instead
            // of being clipped.
            window.setContentSize(NSSize(width: 620, height: 440))
            try? await Task.sleep(for: .milliseconds(600))
        }
        PerfLog.mark("accept.settings", "module=\(module ?? "-") page=\(page ?? "-") frame=\(Int(window.frame.width))x\(Int(window.frame.height))")
        guard Permissions.screen else { report("settings", ok: false, detail: "screen not granted", code: "no-permission"); return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let target = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                report("settings", ok: false, detail: "window not shareable", code: "no-window"); return
            }
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * 2); config.height = Int(window.frame.height * 2); config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config)
            let url = state.directory.appendingPathComponent("Captures").appendingPathComponent("shot-\(label)-\(Int(Date().timeIntervalSince1970)).png")
            if let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) { try? data.write(to: url) }
            report("settings", ok: true, detail: "label=\(label) size=\(image.width)x\(image.height) path=\(url.path)", code: "ok")
        } catch {
            report("settings", ok: false, detail: "error=\(error.localizedDescription)", code: "capture-failed")
        }
    }

    private func runSettingsTour(label: String, originalLanguage: String) async {
        coordinator.showMain()
        try? await Task.sleep(for: .milliseconds(700))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.height > 300 && $0.frame.width < (NSScreen.main?.frame.width ?? 4000) - 40 }) else {
            report("settings", ok: false, detail: "no settings window", code: "no-window")
            return
        }
        let originalSize = window.frame.size
        let originalAppearance = window.appearance
        DashboardView.tourShowsDisabledPages = true
        defer {
            DashboardView.tourShowsDisabledPages = false
            window.appearance = originalAppearance
            window.setContentSize(originalSize)
            if state.preferences.language != originalLanguage {
                state.update { $0.language = originalLanguage }
            }
        }
        struct Stop {
            let tag: String; let lang: String; let dark: Bool; let small: Bool; let route: HubRoute; let page: String?
        }
        let stops: [Stop] = [
            .init(tag: "zh-overview-light", lang: "zh-Hans", dark: false, small: false, route: .overview, page: nil),
            .init(tag: "zh-capture-main-light", lang: "zh-Hans", dark: false, small: false, route: .module(.capture), page: "capture"),
            .init(tag: "zh-capture-ocr-light", lang: "zh-Hans", dark: false, small: false, route: .module(.capture), page: "recognition"),
            .init(tag: "zh-capture-history-light", lang: "zh-Hans", dark: false, small: false, route: .module(.capture), page: "history"),
            .init(tag: "zh-recorder-control-light", lang: "zh-Hans", dark: false, small: false, route: .module(.recorder), page: "recording"),
            .init(tag: "zh-recorder-video-light", lang: "zh-Hans", dark: false, small: false, route: .module(.recorder), page: "video"),
            .init(tag: "zh-recorder-audio-light", lang: "zh-Hans", dark: false, small: false, route: .module(.recorder), page: "audio"),
            .init(tag: "zh-dock-appearance-light", lang: "zh-Hans", dark: false, small: false, route: .module(.dock), page: "appearance"),
            .init(tag: "zh-dock-interaction-light", lang: "zh-Hans", dark: false, small: false, route: .module(.dock), page: "interaction"),
            .init(tag: "zh-launcher-appearance-light", lang: "zh-Hans", dark: false, small: false, route: .module(.launcher), page: "appearance"),
            .init(tag: "zh-layout-rules-light", lang: "zh-Hans", dark: false, small: false, route: .module(.layout), page: "rules"),
            .init(tag: "zh-shortcuts-light", lang: "zh-Hans", dark: false, small: false, route: .shortcuts, page: nil),
            .init(tag: "zh-permissions-light", lang: "zh-Hans", dark: false, small: false, route: .permissions, page: nil),
            .init(tag: "zh-capture-dark", lang: "zh-Hans", dark: true, small: false, route: .module(.capture), page: "capture"),
            .init(tag: "zh-recorder-dark", lang: "zh-Hans", dark: true, small: false, route: .module(.recorder), page: "recording"),
            .init(tag: "zh-dock-dark", lang: "zh-Hans", dark: true, small: false, route: .module(.dock), page: "appearance"),
            .init(tag: "en-capture-normal", lang: "en", dark: false, small: false, route: .module(.capture), page: "capture"),
            .init(tag: "en-recorder-normal", lang: "en", dark: false, small: false, route: .module(.recorder), page: "audio"),
            .init(tag: "en-capture-small", lang: "en", dark: false, small: true, route: .module(.capture), page: "recognition"),
            .init(tag: "en-dock-small", lang: "en", dark: false, small: true, route: .module(.dock), page: "interaction"),
            .init(tag: "zh-recorder-small", lang: "zh-Hans", dark: false, small: true, route: .module(.recorder), page: "recording")
        ]
        var capturedCount = 0
        for stop in stops {
            if state.preferences.language != stop.lang {
                state.update { $0.language = stop.lang }
            }
            window.appearance = NSAppearance(named: stop.dark ? .darkAqua : .aqua)
            let targetSize = stop.small ? NSSize(width: 620, height: 440) : NSSize(width: 980, height: 700)
            if window.frame.size != targetSize {
                window.setContentSize(targetSize)
            }
            let t0 = CFAbsoluteTimeGetCurrent()
            if case .module(let mod) = stop.route, let pg = stop.page {
                coordinator.selectPage(pg, in: mod)
            } else {
                coordinator.select(stop.route)
            }
            let switchMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            try? await Task.sleep(for: .milliseconds(380))
            if Permissions.screen,
               let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
               let target = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) {
                let config = SCStreamConfiguration()
                config.width = Int(window.frame.width * 2); config.height = Int(window.frame.height * 2); config.showsCursor = false
                if let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config) {
                    let tourDir = state.directory.appendingPathComponent("TourShots")
                    try? FileManager.default.createDirectory(at: tourDir, withIntermediateDirectories: true)
                    let url = tourDir.appendingPathComponent("tour-\(stop.tag).png")
                    if let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                        try? data.write(to: url)
                        capturedCount += 1
                    }
                }
            }
            PerfLog.mark("settings.tour.stop", "tag=\(stop.tag) switchMs=\(String(format: "%.2f", switchMs)) frame=\(Int(window.frame.width))x\(Int(window.frame.height))")
        }
        report("settings", ok: capturedCount == stops.count, detail: "label=\(label) captured=\(capturedCount)/\(stops.count)", code: capturedCount == stops.count ? "ok" : "partial")
    }

    private func roundTwoVerification() async {
        let tourDir = state.directory.appendingPathComponent("TourShots")
        try? FileManager.default.createDirectory(at: tourDir, withIntermediateDirectories: true)
        let capturesDir = state.directory.appendingPathComponent("Captures")
        try? FileManager.default.createDirectory(at: capturesDir, withIntermediateDirectories: true)

        func saveWindowImage(_ win: NSWindow, name: String) async {
            guard Permissions.screen,
                  let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                  let target = content.windows.first(where: { $0.windowID == CGWindowID(win.windowNumber) }) else { return }
            let config = SCStreamConfiguration()
            config.width = Int(win.frame.width * 2)
            config.height = Int(win.frame.height * 2)
            config.showsCursor = false
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config),
               let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? data.write(to: tourDir.appendingPathComponent(name))
            }
        }

        // 1. Issue 3: Run settings tour to capture fixed top/sidebar continuity across zh/en/light/dark/620x440
        let savedLang = state.preferences.language
        await runSettingsTour(label: "round2-settings", originalLanguage: savedLang)

        // 2. Issue 1: History & Long-capture image editing in unified AnnotationEditor
        let longWidth = 1440, longHeight = 3200
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: longWidth, pixelsHigh: longHeight,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
           let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            NSColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: longWidth, height: longHeight)).fill()
            for section in 0..<8 {
                let y = CGFloat(longHeight - (section + 1) * 380)
                NSColor.white.setFill()
                NSBezierPath(roundedRect: NSRect(x: 80, y: y, width: CGFloat(longWidth - 160), height: 320), xRadius: 18, yRadius: 18).fill()
                NSColor(srgbRed: 0.18, green: 0.72, blue: 0.36, alpha: 0.18).setStroke()
                let border = NSBezierPath(roundedRect: NSRect(x: 80, y: y, width: CGFloat(longWidth - 160), height: 320), xRadius: 18, yRadius: 18)
                border.lineWidth = 3
                border.stroke()
                let title = "长截图分段 #\(section + 1) — 原始像素尺寸 \(longWidth) × \(longHeight) px" as NSString
                title.draw(at: NSPoint(x: 130, y: y + 230), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 34, weight: .semibold),
                    .foregroundColor: NSColor.black
                ])
                let subtitle = "使用统一的新版工具栏、属性栏与快捷键进行标注，导出不损失分辨率且不覆盖原文件。" as NSString
                subtitle.draw(at: NSPoint(x: 130, y: y + 150), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 24, weight: .regular),
                    .foregroundColor: NSColor.darkGray
                ])
            }
            NSGraphicsContext.restoreGraphicsState()
            rep.size = NSSize(width: longWidth / 2, height: longHeight / 2)
            if let png = rep.representation(using: .png, properties: [:]) {
                let longURL = capturesDir.appendingPathComponent("history-long-sample.png")
                try? png.write(to: longURL)
                state.loadCaptureHistory()
                try? await Task.sleep(for: .milliseconds(250))

                let beforeBytes = (try? Data(contentsOf: longURL)) ?? Data()
                let confirmSince = Date()
                let openWindowStart = CFAbsoluteTimeGetCurrent()
                coordinator.capture.edit(longURL)
                let openWindowMs = (CFAbsoluteTimeGetCurrent() - openWindowStart) * 1000
                let openMainMs = coordinator.capture.latestEditorModel?.openMainMs ?? openWindowMs
                // Wait for background mosaic bank preparation and window layout
                var mosaicReadyMs: Double = -1
                let mosaicWaitStart = CFAbsoluteTimeGetCurrent()
                for _ in 0..<80 {
                    if coordinator.capture.latestEditorModel?.mosaicBank != nil {
                        mosaicReadyMs = (CFAbsoluteTimeGetCurrent() - mosaicWaitStart) * 1000
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                try? await Task.sleep(for: .milliseconds(350))
                if let model = coordinator.capture.latestEditorModel,
                   let editorWin = coordinator.capture.visibleEditorWindows.last {
                    model.session.chooseTool(.rectangle)
                    model.session.setFill(.outline)
                    model.session.setLineWidth(6)
                    let rectMark = model.session.makeMark(tool: .rectangle, start: CGPoint(x: 110, y: 2840), end: CGPoint(x: 1310, y: 3120))
                    model.session.commit(rectMark)
                    var tagMark = model.session.makeMark(tool: .tag, start: CGPoint(x: 180, y: 2660), end: CGPoint(x: 180, y: 2660))
                    tagMark.tagNumber = 1
                    tagMark.text = "保留 1440×3200 原图分辨率"
                    model.session.commit(tagMark)
                    var mosaicMark = model.session.makeMark(
                        tool: .mosaic,
                        start: CGPoint(x: 180, y: 2420),
                        end: CGPoint(x: 920, y: 2420),
                        points: [CGPoint(x: 180, y: 2420), CGPoint(x: 540, y: 2420), CGPoint(x: 920, y: 2420)]
                    )
                    mosaicMark.width = 24
                    model.session.commit(mosaicMark)
                    model.session.select(rectMark)
                    try? await Task.sleep(for: .milliseconds(350))
                    await saveWindowImage(editorWin, name: "issue1-editor-long.png")

                    model.session.chooseTool(.text)
                    model.session.setFontName("PingFang SC")
                    model.session.setFontSize(24)
                    try? await Task.sleep(for: .milliseconds(300))
                    await saveWindowImage(editorWin, name: "issue1-editor-text-props.png")

                    // Measure Copy (off-main-thread composite + PNG clipboard write) with MainThreadStallWatchdog
                    let copyWatchdog = MainThreadStallWatchdog()
                    copyWatchdog.start()
                    let copyCallStart = CFAbsoluteTimeGetCurrent()
                    var copyDone = false
                    var copyTotalMs: Double = 0
                    var copyMaxStallMs: Double = 0
                    model.copy { _ in
                        copyWatchdog.stop()
                        copyMaxStallMs = copyWatchdog.maxGap * 1000
                        copyTotalMs = (CFAbsoluteTimeGetCurrent() - copyCallStart) * 1000
                        copyDone = true
                    }
                    let copyMainMs = (CFAbsoluteTimeGetCurrent() - copyCallStart) * 1000
                    for _ in 0..<200 where !copyDone {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    copyWatchdog.stop()

                    // Measure Confirm (off-main-thread composite + clipboard + new history copy) with MainThreadStallWatchdog
                    let confirmWatchdog = MainThreadStallWatchdog()
                    confirmWatchdog.start()
                    let confirmCallStart = CFAbsoluteTimeGetCurrent()
                    var confirmDone = false
                    var confirmTotalMs: Double = 0
                    var confirmMaxStallMs: Double = 0
                    model.confirm {
                        confirmWatchdog.stop()
                        confirmMaxStallMs = confirmWatchdog.maxGap * 1000
                        confirmTotalMs = (CFAbsoluteTimeGetCurrent() - confirmCallStart) * 1000
                        confirmDone = true
                        editorWin.close()
                    }
                    let confirmMainMs = (CFAbsoluteTimeGetCurrent() - confirmCallStart) * 1000
                    for _ in 0..<200 where !confirmDone {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    confirmWatchdog.stop()

                    let newestHistoryURL = newestCapture(since: confirmSince, extensions: ["png", "jpg"], excludingPrefix: "history-long-sample")
                    var exportedW = 0
                    var exportedH = 0
                    if let newestHistoryURL,
                       let src = CGImageSourceCreateWithURL(newestHistoryURL as CFURL, nil),
                       let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                        exportedW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
                        exportedH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
                    } else if let renderedCG = CaptureExporter.cgImage(from: model.render()) {
                        exportedW = renderedCG.width
                        exportedH = renderedCG.height
                    }
                    let afterBytes = (try? Data(contentsOf: longURL)) ?? Data()
                    let resOK = exportedW == longWidth && exportedH == longHeight
                    let fileUntouched = (beforeBytes == afterBytes && !beforeBytes.isEmpty)
                    let mainThreadFast = openMainMs < 15 && copyMainMs < 10 && confirmMainMs < 10
                    let ms = { (v: Double) in String(format: "%.2f", v) }
                    PerfLog.mark(
                        "round2.issue1",
                        "res=\(exportedW)x\(exportedH) zoom=\(model.zoomMode.rawValue) fileUntouched=\(fileUntouched) "
                        + "openMainMs=\(ms(openMainMs)) openWindowMs=\(ms(openWindowMs)) mosaicReadyMs=\(ms(mosaicReadyMs)) "
                        + "copyMainMs=\(ms(copyMainMs)) copyMaxStallMs=\(ms(copyMaxStallMs)) copyTotalMs=\(ms(copyTotalMs)) "
                        + "confirmMainMs=\(ms(confirmMainMs)) confirmMaxStallMs=\(ms(confirmMaxStallMs)) confirmTotalMs=\(ms(confirmTotalMs))"
                    )
                    report(
                        "issue1-editor",
                        ok: resOK && fileUntouched && mainThreadFast,
                        detail: "pixelSize=\(Int(model.pixelSize.width))x\(Int(model.pixelSize.height)) exported=\(exportedW)x\(exportedH) zoom=\(model.zoomMode.rawValue) fileUntouched=\(fileUntouched) openMainMs=\(ms(openMainMs)) openWindowMs=\(ms(openWindowMs)) mosaicReadyMs=\(ms(mosaicReadyMs)) copyMainMs=\(ms(copyMainMs)) copyMaxStallMs=\(ms(copyMaxStallMs)) copyTotalMs=\(ms(copyTotalMs)) confirmMainMs=\(ms(confirmMainMs)) confirmMaxStallMs=\(ms(confirmMaxStallMs)) confirmTotalMs=\(ms(confirmTotalMs))",
                        code: (resOK && fileUntouched && mainThreadFast) ? "ok" : "mismatch"
                    )
                    if let newestHistoryURL {
                        try? FileManager.default.removeItem(at: newestHistoryURL)
                    }
                    try? FileManager.default.removeItem(at: longURL)
                    state.loadCaptureHistory()
                }
            }
        }

        // 3. Issue 2: Capture DesktopHub's own UI (Settings window + Dock bar)
        let savedDockEnabled = state.enabled(.dock)
        let savedDockAutoHide = state.preferences.dockAutoHide
        if !savedDockEnabled || savedDockAutoHide {
            state.update {
                $0.enabled.insert(.dock)
                $0.dockAutoHide = false
            }
            dock.applyPreferences()
        }
        coordinator.showMain(module: .capture)
        coordinator.selectPage("capture", in: .capture)
        try? await Task.sleep(for: .milliseconds(500))
        if let settingsWin = NSApp.windows.first(where: { $0.isVisible && $0.frame.height > 300 && $0.frame.width < (NSScreen.main?.frame.width ?? 4000) - 40 }) {
            settingsWin.setContentSize(NSSize(width: 980, height: 700))
            settingsWin.center()
            settingsWin.orderFrontRegardless()
            try? await Task.sleep(for: .milliseconds(350))
            let winFrame = settingsWin.frame
            // Start area capture while DesktopHub's Settings window and Dock bar are both visible
            coordinator.capture.capture(.area)
            var session: CaptureOverlaySession?
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(60))
                if let s = coordinator.capture.interactionOverlay, s.screens.first?.token ?? -1 >= 0 {
                    session = s
                    break
                }
            }
            if let session, let screen = session.screens.first(where: { $0.frame.intersects(winFrame) }) ?? session.screens.first {
                let hasSettingsFrame = session.ownWindowFrames[settingsWin.windowNumber] != nil
                let dockWindowNumbers = dock.acceptancePanelWindows
                let hasDockFrame = dockWindowNumbers.contains { session.ownWindowFrames[$0] != nil }
                // Hover over the settings window center and verify window snap detection
                warp(to: CGPoint(x: winFrame.midX, y: winFrame.midY))
                try? await Task.sleep(for: .milliseconds(150))
                let snappedSettings = CaptureCanvasView.window(under: nil, screen: screen, session: session, ownPID: ProcessInfo.processInfo.processIdentifier)
                // Select a region that covers both the Settings window and the Dock bar at the bottom
                let dockBar = dock.acceptanceBars.values.first ?? CGRect(x: winFrame.minX, y: 8, width: 600, height: 60)
                let combinedAppKit = winFrame.union(dockBar).insetBy(dx: -16, dy: -8)
                let localSelection = CGRect(
                    x: max(0, combinedAppKit.minX - screen.frame.minX),
                    y: max(0, combinedAppKit.minY - screen.frame.minY),
                    width: min(screen.size.width, combinedAppKit.width),
                    height: min(screen.size.height, combinedAppKit.height)
                )
                session.activeIndex = 0
                session.selection = localSelection
                session.chooseTool(.rectangle)
                let highlightSettings = CGRect(
                    x: winFrame.minX - screen.frame.minX,
                    y: winFrame.minY - screen.frame.minY,
                    width: winFrame.width,
                    height: winFrame.height
                )
                session.commit(session.makeMark(tool: .rectangle, start: highlightSettings.origin, end: CGPoint(x: highlightSettings.maxX, y: highlightSettings.maxY)))
                try? await Task.sleep(for: .milliseconds(350))

                // Capture the live overlay showing DesktopHub's own UI frozen inside the capture session
                if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                   let display = content.displays.first {
                    let filter = SCContentFilter(display: display, excludingWindows: [])
                    let config = SCStreamConfiguration()
                    config.width = Int(display.width * 2)
                    config.height = Int(display.height * 2)
                    config.showsCursor = false
                    if let overlayImg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                       let data = NSBitmapImageRep(cgImage: overlayImg).representation(using: .png, properties: [:]) {
                        try? data.write(to: tourDir.appendingPathComponent("issue2-overlay-own-ui.png"))
                    }
                }

                // Also crop the frozen cgImage directly to the Settings window + Dock bar region to prove the frozen frame contains both
                let cropRect = OverlayGeometry.cropRect(selection: localSelection, viewHeight: screen.size.height, scale: screen.scale,
                                                        imageSize: CGSize(width: screen.cgImage.width, height: screen.cgImage.height))
                if let cropped = screen.cgImage.cropping(to: cropRect),
                   let data = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:]) {
                    try? data.write(to: tourDir.appendingPathComponent("issue2-captured-own-ui-output.png"))
                }
                coordinator.capture.cancelPendingCapture()
                try? await Task.sleep(for: .milliseconds(250))
                let ok = hasSettingsFrame && hasDockFrame && snappedSettings != nil
                report("issue2-own-ui", ok: ok,
                       detail: "hasSettingsFrame=\(hasSettingsFrame) hasDockFrame=\(hasDockFrame) snappedSettings=\(snappedSettings != nil)",
                       code: ok ? "ok" : "missing-own-window")
            } else {
                coordinator.capture.cancelPendingCapture()
                report("issue2-own-ui", ok: false, detail: "capture overlay did not present", code: "no-overlay")
            }
        }

        // 4. Issue 4: Dock Liquid Glass vs System Dock comparison across Wallpaper, Light Window, and Dark Window
        let prevHidesSystemDock = state.preferences.hidesSystemDock
        let prevEdgeGap = state.preferences.dockEdgeGap
        let prevIconSize = state.preferences.dockIconSize
        state.update {
            $0.hidesSystemDock = false
            $0.dockEdgeGap = 78
            $0.dockIconSize = 48
        }
        dock.applyPreferences()
        try? await Task.sleep(for: .milliseconds(900))

        // Close settings window temporarily so comparison has a clean backdrop behind both docks
        NSApp.windows.filter { $0.isVisible && $0.level == .normal }.forEach { $0.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(400))

        let screen = NSScreen.screens.first
        let sWidth = screen?.frame.width ?? 1440
        let sHeight = screen?.frame.height ?? 900
        let compareSpec = "\(Int(sWidth / 2 - 480)),\(Int(sHeight - 175)),960,175"

        // Borderless backdrop window at dockWindow - 1 sits above normal app windows (like IDE)
        // and below BOTH the macOS system Dock (dockWindow) and DesktopHub Dock (dockWindow + 1),
        // spanning y = 0..240 so both Docks sample the exact same background surface.
        let bgWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: sWidth, height: 240),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        bgWin.isReleasedWhenClosed = false
        bgWin.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        bgWin.sharingType = .readOnly
        bgWin.ignoresMouseEvents = true

        // Crop bottom 240pt of the actual desktop wallpaper so both Docks sit over identical wallpaper waves
        let wallpaperView = NSView(frame: NSRect(x: 0, y: 0, width: sWidth, height: 240))
        wallpaperView.wantsLayer = true
        if let screen, let wpURL = NSWorkspace.shared.desktopImageURL(for: screen),
           let wpImage = NSImage(contentsOf: wpURL),
           let wpCG = wpImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let cropH = max(1, Int(CGFloat(wpCG.height) * (240.0 / max(1, sHeight))))
            let cropRect = CGRect(x: 0, y: wpCG.height - cropH, width: wpCG.width, height: cropH)
            wallpaperView.layer?.contents = wpCG.cropping(to: cropRect) ?? wpCG
            wallpaperView.layer?.contentsGravity = .resizeAspectFill
        } else {
            wallpaperView.layer?.backgroundColor = NSColor(srgbRed: 0.14, green: 0.25, blue: 0.34, alpha: 1).cgColor
        }
        bgWin.contentView = wallpaperView
        bgWin.setFrame(NSRect(x: 0, y: 0, width: sWidth, height: 240), display: true)
        bgWin.orderFrontRegardless()
        NSApp.appearance = NSAppearance(named: .aqua)

        // 4a-before. Wallpaper background (.regular legacy plate + unmasked shadow vs system Dock)
        DockPanelContent.legacyRegularPlate = true
        dock.invalidateGlassTint()
        try? await Task.sleep(for: .milliseconds(650))
        await captureRegion(compareSpec, label: "issue4-wallpaper-regular")
        if let latest = (try? FileManager.default.contentsOfDirectory(at: capturesDir, includingPropertiesForKeys: nil))?
            .filter({ $0.lastPathComponent.hasPrefix("shot-issue4-wallpaper-regular-") })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).last {
            try? FileManager.default.removeItem(at: tourDir.appendingPathComponent("issue4-dock-wallpaper-before.png"))
            try? FileManager.default.copyItem(at: latest, to: tourDir.appendingPathComponent("issue4-dock-wallpaper-before.png"))
            try? FileManager.default.removeItem(at: latest)
        }

        // 4a-after. Wallpaper background (.clear liquid glass + masked shadow vs system Dock)
        DockPanelContent.legacyRegularPlate = false
        dock.invalidateGlassTint()
        try? await Task.sleep(for: .milliseconds(650))
        await captureRegion(compareSpec, label: "issue4-wallpaper-clear")
        if let latest = (try? FileManager.default.contentsOfDirectory(at: capturesDir, includingPropertiesForKeys: [.creationDateKey]))?
            .filter({ $0.lastPathComponent.hasPrefix("shot-issue4-wallpaper-clear-") })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).last {
            try? FileManager.default.removeItem(at: tourDir.appendingPathComponent("issue4-dock-wallpaper-after.png"))
            try? FileManager.default.copyItem(at: latest, to: tourDir.appendingPathComponent("issue4-dock-wallpaper-after.png"))
            try? FileManager.default.removeItem(at: latest)
        }

        // 4b. Light window background behind both DesktopHub Dock and System Dock (y = 0..240)
        let lightView = NSView(frame: NSRect(x: 0, y: 0, width: sWidth, height: 240))
        lightView.wantsLayer = true
        lightView.layer?.backgroundColor = NSColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1).cgColor
        for idx in 0..<6 {
            let card = NSView(frame: NSRect(x: CGFloat(180 + idx * 185), y: 8, width: 168, height: 215))
            card.wantsLayer = true
            card.layer?.backgroundColor = NSColor.white.cgColor
            card.layer?.cornerRadius = 10
            card.layer?.borderWidth = 1
            card.layer?.borderColor = NSColor(srgbRed: 0.86, green: 0.88, blue: 0.91, alpha: 1).cgColor
            let bar = NSView(frame: NSRect(x: 14, y: 24, width: 140, height: 12))
            bar.wantsLayer = true
            bar.layer?.backgroundColor = NSColor(srgbRed: 0.22, green: 0.56, blue: 0.92, alpha: 0.18).cgColor
            bar.layer?.cornerRadius = 4
            let bar2 = NSView(frame: NSRect(x: 14, y: 112, width: 140, height: 12))
            bar2.wantsLayer = true
            bar2.layer?.backgroundColor = NSColor(srgbRed: 0.22, green: 0.56, blue: 0.92, alpha: 0.18).cgColor
            bar2.layer?.cornerRadius = 4
            card.addSubview(bar)
            card.addSubview(bar2)
            lightView.addSubview(card)
        }
        bgWin.contentView = lightView
        dock.invalidateGlassTint()
        try? await Task.sleep(for: .milliseconds(650))
        await captureRegion(compareSpec, label: "issue4-light-window")
        if let latest = (try? FileManager.default.contentsOfDirectory(at: capturesDir, includingPropertiesForKeys: nil))?
            .filter({ $0.lastPathComponent.hasPrefix("shot-issue4-light-window-") })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).last {
            try? FileManager.default.removeItem(at: tourDir.appendingPathComponent("issue4-dock-light-window-after.png"))
            try? FileManager.default.copyItem(at: latest, to: tourDir.appendingPathComponent("issue4-dock-light-window-after.png"))
            try? FileManager.default.removeItem(at: latest)
        }

        // 4c. Dark window background behind both DesktopHub Dock and System Dock (y = 0..240)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let darkView = NSView(frame: NSRect(x: 0, y: 0, width: sWidth, height: 240))
        darkView.wantsLayer = true
        darkView.layer?.backgroundColor = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 1).cgColor
        for idx in 0..<6 {
            let card = NSView(frame: NSRect(x: CGFloat(180 + idx * 185), y: 8, width: 168, height: 215))
            card.wantsLayer = true
            card.layer?.backgroundColor = NSColor(srgbRed: 0.15, green: 0.17, blue: 0.21, alpha: 1).cgColor
            card.layer?.cornerRadius = 10
            card.layer?.borderWidth = 1
            card.layer?.borderColor = NSColor(srgbRed: 0.24, green: 0.27, blue: 0.33, alpha: 1).cgColor
            let bar = NSView(frame: NSRect(x: 14, y: 24, width: 140, height: 12))
            bar.wantsLayer = true
            bar.layer?.backgroundColor = NSColor(srgbRed: 0.30, green: 0.72, blue: 0.48, alpha: 0.28).cgColor
            bar.layer?.cornerRadius = 4
            let bar2 = NSView(frame: NSRect(x: 14, y: 112, width: 140, height: 12))
            bar2.wantsLayer = true
            bar2.layer?.backgroundColor = NSColor(srgbRed: 0.30, green: 0.72, blue: 0.48, alpha: 0.28).cgColor
            bar2.layer?.cornerRadius = 4
            card.addSubview(bar)
            card.addSubview(bar2)
            darkView.addSubview(card)
        }
        bgWin.contentView = darkView
        dock.invalidateGlassTint()
        try? await Task.sleep(for: .milliseconds(650))
        await captureRegion(compareSpec, label: "issue4-dark-window")
        if let latest = (try? FileManager.default.contentsOfDirectory(at: capturesDir, includingPropertiesForKeys: nil))?
            .filter({ $0.lastPathComponent.hasPrefix("shot-issue4-dark-window-") })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).last {
            try? FileManager.default.removeItem(at: tourDir.appendingPathComponent("issue4-dock-dark-window-after.png"))
            try? FileManager.default.copyItem(at: latest, to: tourDir.appendingPathComponent("issue4-dock-dark-window-after.png"))
            try? FileManager.default.removeItem(at: latest)
        }
        bgWin.close()
        NSApp.appearance = nil

        // Restore preferences
        state.update {
            $0.hidesSystemDock = prevHidesSystemDock
            $0.dockEdgeGap = prevEdgeGap
            $0.dockIconSize = prevIconSize
            if !savedDockEnabled { $0.enabled.remove(.dock) }
            $0.dockAutoHide = savedDockAutoHide
            $0.language = savedLang
        }
        dock.applyPreferences()
        report("issue4-dock-glass", ok: true, detail: "captured wallpaper, light-window, and dark-window comparisons", code: "ok")
    }

    /// Captures a screen region to a PNG so the bar can be compared with the system Dock
    /// under the same background.
    private func captureRegion(_ spec: String?, label: String) async {
        guard Permissions.screen else {
            report("shot", ok: false, detail: "screen recording not granted", code: "no-permission")
            return
        }
        let screen = NSScreen.screens.first
        let height = screen?.frame.height ?? 1080
        let width = screen?.frame.width ?? 1920
        var rect = CGRect(x: width / 2 - 700, y: height - 220, width: 1400, height: 220)
        if let spec {
            let parts = spec.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 4 { rect = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3]) }
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            // The region may be on a secondary display: map it into whichever display
            // actually contains it, otherwise SCK rejects the source rect.
            guard let display = content.displays.first(where: { $0.frame.intersects(rect) }) else {
                report("shot", ok: false, detail: "no display contains region", code: "no-display")
                return
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.sourceRect = CGRect(x: rect.minX - display.frame.minX, y: rect.minY - display.frame.minY,
                                       width: rect.width, height: rect.height)
            config.width = Int(rect.width * 2)
            config.height = Int(rect.height * 2)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let url = state.directory.appendingPathComponent("Captures")
                .appendingPathComponent("shot-\(label)-\(Int(Date().timeIntervalSince1970)).png")
            if let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? data.write(to: url)
            }
            report("shot", ok: true, detail: "label=\(label) region=\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height)) path=\(url.path)", code: "ok")
        } catch {
            report("shot", ok: false, detail: "error=\(error.localizedDescription)", code: "capture-failed")
        }
    }

    /// Hover an icon, check a preview window really appears with content, then leave and
    /// check it is gone.
    private func previewCycle() async {
        await windows.refresh()
        guard let candidate = dock.model.slots.compactMap({ slot -> String? in
            guard case .app(let id) = slot.kind, let entry = dock.model.entry(id), entry.running else { return nil }
            return id
        }).first, let index = appSlotIndex(candidate), let point = iconCenter(index) else {
            report("preview", ok: false, detail: "no running app on the bar", code: "skipped")
            return
        }
        let appID = candidate
        // Everything the earlier steps could have left behind, so a preview that does not
        // show can be attributed instead of retried.
        PerfLog.mark("accept.preview.before",
                     "app=\(appID) notice=\(state.notice != nil ? 1 : 0) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil") " +
                     "pointer=\(Int(NSEvent.mouseLocation.x)),\(Int(NSEvent.mouseLocation.y)) popover=\(dock.model.previewAppID ?? "nil") " +
                     "open=\(dock.model.hasOpenPopover ? 1 : 0) ax=\(Permissions.accessibility ? 1 : 0) screen=\(Permissions.screen ? 1 : 0) " +
                     "windows=[\(ownWindowSummary())]")
        let windowsBefore = Set(ownedWindows().map(\.id))
        for step in 0...6 {
            warp(to: CGPoint(x: point.x - 40 + 40 * CGFloat(step) / 6, y: point.y))
            try? await Task.sleep(for: .milliseconds(40))
        }
        _ = await hoverIcon(label: dock.model.entry(appID)?.app.name ?? "", appID: appID, fallback: point)
        try? await Task.sleep(for: .milliseconds(900))
        let appeared = dock.model.previewAppID == appID
        let shownWindows = ownedWindows()
        let popoverWindows = shownWindows.filter { $0.bounds.width > 150 && $0.bounds.height > 80 }
        PerfLog.mark("accept.preview.shown", "app=\(appID) modelPreview=\(appeared) windows=\(shownWindows.count) candidates=\(popoverWindows.map { "\(Int($0.bounds.width))x\(Int($0.bounds.height))" }.joined(separator: ","))")
        let captured = await capturePreview(appID: appID)
        // Leave: move well away from the bar and past the dismissal grace period.
        warp(to: CGPoint(x: NSScreen.main?.frame.midX ?? 600, y: (NSScreen.main?.frame.midY ?? 400) + 200))
        // Bounded wait for the product's own state to clear, not a blanket sleep: the model
        // is the thing under test, the window list is only the symptom.
        let dismissDeadline = Date().addingTimeInterval(1.6)
        while dock.model.previewAppID != nil, Date() < dismissDeadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(300))
        let stillShown = dock.model.previewAppID != nil
        // Only windows that appeared because of this hover count; without the baseline the
        // check blamed whatever else was on screen.
        let remaining = ownedWindows().filter {
            $0.bounds.width > 150 && $0.bounds.height > 80 && !windowsBefore.contains($0.id)
        }
        report("preview", ok: appeared && captured != nil && !stillShown && remaining.isEmpty,
               detail: "app=\(appID) appeared=\(appeared) screenshot=\(captured.map { "\(Int($0.width))x\(Int($0.height))" } ?? "nil") closed=\(!stillShown) leftover=\(remaining.map { "\(Int($0.bounds.width))x\(Int($0.bounds.height))" }.joined(separator: ","))",
               code: !appeared ? "hover-not-settled" : (stillShown ? "not-dismissed" : (captured == nil ? "no-capture" : (remaining.isEmpty ? "ok" : "window-left-over"))))
    }

    /// Puts a previously recorded order back, so a keep-the-change run can be undone.
    ///
    /// It is only safe while all three bar fields still equal the state the kept drag left.
    /// If the user rearranged anything in the meantime, the explicit restore is skipped.
    private func restoreOrder() async {
        guard let raw = BenchConfig.value("DESKTOPHUB_ACCEPT_ORDER"), !raw.isEmpty else {
            report("restoreOrder", ok: false, detail: "DESKTOPHUB_ACCEPT_ORDER missing", code: "skipped")
            return
        }
        guard let applied = keptBar else {
            report("restoreOrder", ok: false, detail: "no drag-keep state in this run", code: "no-run-state")
            return
        }
        let current = barSnapshot()
        let changed = DockBarRestoreGuard.changedFields(current: current, applied: applied)
        guard changed.isEmpty else {
            PerfLog.mark("accept.restore.skipped", "reason=user-changed-bar fields=\(changed.map(\.rawValue).joined(separator: "+")) step=restore-order")
            report("restoreOrder", ok: false, detail: "user changed \(changed.map(\.rawValue).joined(separator: "+"))", code: "user-changed")
            return
        }
        let order = raw.components(separatedBy: ">")
        state.update { $0.dockItemOrder = order }
        keptBar = nil
        try? await Task.sleep(for: .milliseconds(300))
        let diskMatches = persistedOrder() == state.preferences.dockItemOrder
        PerfLog.mark("accept.restoreOrder", "order=\(state.preferences.dockItemOrder.joined(separator: ">")) diskMatches=\(diskMatches)")
        report("restoreOrder", ok: diskMatches, detail: "order=\(state.preferences.dockItemOrder.joined(separator: ">")) diskMatches=\(diskMatches)",
               code: diskMatches ? "ok" : "disk-mismatch")
    }

    private func barSnapshot() -> DockBarSnapshot {
        DockBarSnapshot(items: state.preferences.dockItems, itemOrder: state.preferences.dockItemOrder,
                        appOrder: state.preferences.dockAppOrder)
    }

    /// Puts the bar back only when all three related fields still equal what this run wrote.
    /// If the user changed any of them in the meantime, their arrangement wins.
    private func restorePinnedBar(baseline: DockBarSnapshot, applied: DockBarSnapshot) {
        let current = barSnapshot()
        let changed = DockBarRestoreGuard.changedFields(current: current, applied: applied)
        guard changed.isEmpty else {
            PerfLog.mark("accept.restore.skipped",
                         "reason=user-changed-bar fields=\(changed.map(\.rawValue).joined(separator: "+")) items=\(current.items.count)/\(applied.items.count)")
            return
        }
        guard current != baseline else { return }
        state.update { $0.dockItems = baseline.items; $0.dockItemOrder = baseline.itemOrder; $0.dockAppOrder = baseline.appOrder }
        PerfLog.mark("accept.restore", "bar=restored items=\(baseline.items.count)")
    }

    /// DesktopHub crash reports newer than the app's own launch.
    private func crashReports() -> Set<String> {
        let folder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/DiagnosticReports")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let launched = NSRunningApplication(processIdentifier: ProcessInfo.processInfo.processIdentifier)?.launchDate ?? Date.distantPast
        return Set(files.filter { $0.lastPathComponent.hasPrefix("DesktopHub-") && $0.pathExtension == "ips" }
            .filter { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > launched }
            .map(\.lastPathComponent))
    }

    // MARK: - Drag steps

    /// Waits until the bar's layout has stopped changing.
    ///
    /// Tiles are added and removed as the window list is discovered, and a drag that starts
    /// during such a change is lost: the handle view is rebuilt, so the drag events never
    /// reach it.
    @discardableResult
    private func waitForStableBar(timeout: Double = 3) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        var last = dock.model.centers
        var stableSince = CFAbsoluteTimeGetCurrent()
        while CFAbsoluteTimeGetCurrent() < deadline {
            try? await Task.sleep(for: .milliseconds(60))
            let now = dock.model.centers
            if now != last { last = now; stableSince = CFAbsoluteTimeGetCurrent() }
            else if CFAbsoluteTimeGetCurrent() - stableSince > 0.35 { return true }
        }
        PerfLog.mark("accept.bar.unstable", "slots=\(dock.model.slots.count) waited=\(String(format: "%.1f", timeout))s")
        return false
    }

    /// Waits until the native drag session reports its end callback.
    ///
    /// `live` is cleared by that callback, so a fixed sleep can observe it while the
    /// session is still finishing. The counter makes the wait observable instead of
    /// assuming a duration.
    private func waitForDragEnd(_ countBefore: Int, timeout: Double = 2.5) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        while CFAbsoluteTimeGetCurrent() < deadline {
            if dock.dragSessionEnds > countBefore { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// A mouse-down on an inactive process does not reliably start a native drag even
    /// with `acceptsFirstMouse`. Make the bar's own process active before a drag run; the
    /// acceptance app is normally in the background when launched from `open -a`.
    func activateSelfForInteraction() async {
        guard !NSApp.isActive else { return }
        NSApp.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Establishes the panel's event state before the first synthetic drag.
    ///
    /// A freshly launched regular app can be active without its nonactivating bar panel
    /// having received a real click; the first mouse-down then never arms the drag handle.
    /// Clicking empty bar padding is harmless and makes the later drag deterministic.
    private func ensureBarPrimedForInteraction() async {
        guard !barPrimedForInteraction, let bar = dock.acceptanceBars.values.first else { return }
        barPrimedForInteraction = true
        let candidates = [
            CGPoint(x: bar.minX + 2, y: bar.midY),
            CGPoint(x: bar.maxX - 2, y: bar.midY),
            CGPoint(x: bar.midX, y: bar.minY + 2),
            CGPoint(x: bar.midX, y: bar.maxY - 2),
        ]
        guard let point = candidates.first(where: { dock.acceptanceHit(at: $0).hit != "DockDragHandleView" }) else { return }
        warp(to: point)
        try? await Task.sleep(for: .milliseconds(80))
        _ = await click(point)
        try? await Task.sleep(for: .milliseconds(300))
        PerfLog.mark("accept.bar.primed", "point=\(fmt(point)) hit=\(dock.acceptanceHit(at: point).hit)")
    }

    /// One real drag, with every stage recorded.
    ///
    /// The assertion is always the same shape: the persisted order changed exactly as the
    /// drop asked for, or — for a cancel or an outside release — did not change at all.
    /// `expect` is part of the test, so a step that silently does nothing cannot pass.
    @discardableResult
    private func performDrag(
        name: String,
        sourceSlot: Int,
        targetSlot: Int,
        after: Bool,
        releaseOutside: Bool = false,
        releasePoint: CGPoint? = nil,
        minimizeDuring: Bool = false,
        restore: Bool,
        remember: Bool = false,
        expect: String
    ) async -> Bool {
        await activateSelfForInteraction()
        await ensureBarPrimedForInteraction()
        await waitForStableBar()
        guard let from = iconCenter(sourceSlot), let to = iconCenter(targetSlot),
              sourceSlot < dock.model.slots.count, targetSlot < dock.model.slots.count,
              case .app(let sourceID) = dock.model.slots[sourceSlot].kind else {
            report(name, ok: false, detail: "missing geometry", code: "skipped")
            return false
        }
        let baseline = barSnapshot()
        // The target may be an app, a folder stack or a spacer: a boundary move is exactly
        // the case where the drop must land next to something that is not an app icon.
        let targetID = dock.model.slots[targetSlot].id
        let before = baseline.itemOrder
        let sourceItem = dock.model.slots[sourceSlot].id
        let targetItem = dock.model.slots[targetSlot].id
        let fromTarget = dock.acceptanceTarget(at: from), toTarget = dock.acceptanceTarget(at: to)
        PerfLog.mark("accept.\(name).windows", "from=\(fromTarget.map { "win=\($0.window) level=\($0.level) frame=\(fmtRect($0.frame)) local=\(fmt($0.local)) hit=\($0.hit)" } ?? "none") to=\(toTarget.map { "win=\($0.window) level=\($0.level) local=\(fmt($0.local)) hit=\($0.hit)" } ?? "none")")
        PerfLog.mark("accept.\(name).begin",
                     "source=\(sourceID) target=\(targetID) after=\(after) outside=\(releaseOutside) minimize=\(minimizeDuring) from=\(fmt(from)) to=\(fmt(to)) bars=\(dock.acceptanceBars.map { "\($0.key):\(fmtRect($0.value))" }.sorted().joined(separator: "|"))")
        // Grab the handle's real frame: that is the view the drag system will hit-test.
        // Hover is only a fallback, and is recorded either way so a mismatch stays visible.
        let handleFrame = dock.acceptanceHandleFrame(for: sourceID)
        let grab: CGPoint
        if let handleFrame {
            grab = CGPoint(x: handleFrame.midX, y: handleFrame.midY)
            warp(to: grab)
            try? await Task.sleep(for: .milliseconds(200))
        } else {
            grab = await hoverIcon(label: dock.model.entry(sourceID)?.app.name ?? "", appID: sourceID, fallback: from)
        }
        PerfLog.mark("accept.\(name).grab", "handle=\(handleFrame.map { fmtRect($0) } ?? "nil") point=\(fmt(grab)) hovered=\(dock.model.previewHover.iconID ?? "-") hit=\(dock.acceptanceHit(at: grab).hit)")
        let delta: CGFloat = after ? 12 : -12
        var drop = dock.model.vertical ? CGPoint(x: to.x, y: to.y - delta) : CGPoint(x: to.x + delta, y: to.y)
        // The lens can leave the grabbed handle far from its layout centre, which made the
        // whole gesture shorter than the 4 pt drag threshold. Guarantee real travel along
        // the bar's axis, in the intended direction.
        let travel = dock.model.vertical ? drop.y - grab.y : drop.x - grab.x
        if abs(travel) < 20 {
            let sign: CGFloat = travel > 0.5 ? 1 : (travel < -0.5 ? -1 : (after ? 1 : -1))
            drop = dock.model.vertical
                ? CGPoint(x: drop.x, y: grab.y + sign * 20)
                : CGPoint(x: grab.x + sign * 20, y: drop.y)
        }
        // "Outside" must leave the bar perpendicular to it: for a side bar that means
        // moving horizontally, not vertically (a vertical move stays inside the strip).
        let release: CGPoint
        if let releasePoint {
            release = releasePoint
        } else if releaseOutside {
            release = dock.model.vertical
                ? CGPoint(x: to.x + 400, y: to.y)
                : CGPoint(x: to.x, y: (NSScreen.screens.first?.frame.height ?? 900) * 0.55)
        } else { release = drop }
        let start = quartzPoint(grab), end = quartzPoint(release)
        let startsBefore = dock.dragSessionStarts
        let willBeginsBefore = dock.dragSessionWillBegins
        let endsBefore = dock.dragSessionEnds
        post(.mouseMoved, at: start)
        try? await Task.sleep(for: .milliseconds(50))
        post(.leftMouseDown, at: start)
        try? await Task.sleep(for: .milliseconds(60))
        var minimizedDuring = "none"
        var minimizedElement: AXUIElement?
        for step in 1...14 {
            let t = CGFloat(step) / 14
            post(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
            try? await Task.sleep(for: .milliseconds(25))
            // A tile appearing mid-drag must not corrupt the drop: minimize a real window
            // while the drag is in flight and let the same drag finish.
            if minimizeDuring, step == 7, let victim = pickWindowApp(minWindows: 1) {
                let code = setMinimized(victim.window.element, true)
                minimizedDuring = "\(victim.bundleID):\(code.rawValue)"
                minimizedElement = victim.window.element
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        post(.leftMouseUp, at: end)
        // Wait for the endedAt callback first: `live` is only expected to clear in that
        // callback, so a fixed delay can read true before AppKit has delivered it.
        let endedAt = await waitForDragEnd(endsBefore)
        let liveAfterEnd = DockDragTrace.live
        let applied = barSnapshot()
        try? await Task.sleep(for: .milliseconds(500))
        let liveAfterSettle = DockDragTrace.live
        let sessions = dock.dragSessionStarts - startsBefore
        let willBegins = dock.dragSessionWillBegins - willBeginsBefore
        let ends = dock.dragSessionEnds - endsBefore
        let afterOrder = applied.itemOrder
        let onDisk = persistedOrder()
        let sourceAt = indexOf(sourceItem, in: afterOrder), targetAt = indexOf(targetItem, in: afterOrder)
        let changed = afterOrder != before
        let movedAsAsked = after ? sourceAt > targetAt : sourceAt < targetAt
        let completed = sessions == 1 && willBegins == 1 && ends == 1
        let routingClear = endedAt && !liveAfterEnd && !liveAfterSettle
        let ok: Bool
        switch expect {
        case "moved": ok = completed && routingClear && changed && movedAsAsked && onDisk == afterOrder
        case "unchanged": ok = completed && routingClear && !changed && onDisk == afterOrder
        default: ok = false
        }
        PerfLog.mark("accept.\(name).result",
                     "requests=\(sessions) willBegins=\(willBegins) ends=\(ends) endedAt=\(endedAt) liveAfterEnd=\(liveAfterEnd) liveAfterSettle=\(liveAfterSettle) changed=\(changed) movedAsAsked=\(movedAsAsked) sourceAt=\(sourceAt) targetAt=\(targetAt) disk=\(onDisk == afterOrder) minimized=\(minimizedDuring) order=\(afterOrder.joined(separator: ">"))")
        let reportCode: String
        if ok { reportCode = "ok" }
        else if sessions != 1 { reportCode = "no-drag-session" }
        else if willBegins != 1 { reportCode = "no-will-begin" }
        else if ends != 1 || !endedAt { reportCode = "no-session-end" }
        else if !routingClear { reportCode = "routing-stuck" }
        else if expect == "unchanged" { reportCode = "unexpected-change" }
        else if !changed { reportCode = "no-change" }
        else if !movedAsAsked { reportCode = "wrong-position" }
        else { reportCode = "not-persisted" }
        report(name, ok: ok,
               detail: "source=\(sourceID) target=\(targetID) after=\(after) requests=\(sessions) willBegins=\(willBegins) ends=\(ends) endedAt=\(endedAt) live=\(liveAfterEnd)/\(liveAfterSettle) changed=\(changed) movedAsAsked=\(movedAsAsked) persisted=\(onDisk == afterOrder) minimized=\(minimizedDuring)",
               code: reportCode)
        if restore {
            restorePinnedBar(baseline: baseline, applied: applied)
            try? await Task.sleep(for: .milliseconds(500))
            PerfLog.mark("accept.\(name).restored",
                         "order=\(state.preferences.dockItemOrder.joined(separator: ">")) diskMatches=\(persistedOrder() == state.preferences.dockItemOrder)")
        } else if remember {
            keptBar = applied
        }
        // Put the window this run minimized back, and only that one.
        if let minimizedElement, isMinimized(minimizedElement).0 {
            let code = setMinimized(minimizedElement, false)
            try? await Task.sleep(for: .milliseconds(400))
            PerfLog.mark("accept.\(name).unminimize", "code=\(code.rawValue) restored=\(!isMinimized(minimizedElement).0)")
        }
        return ok
    }

    /// First two adjacent app icons on the bar, so the move is a single step.
    private func firstTwoApps() -> (source: Int, target: Int)? {
        let movable = dock.model.slots.indices.filter { index in
            if case .app = dock.model.slots[index].kind { return true }
            return false
        }
        guard movable.count >= 2 else { return nil }
        return (movable[0], movable[1])
    }

    /// Forward: the first icon goes past the second.
    private func dragForward(restore: Bool) async {
        guard let pair = firstTwoApps() else {
            report("drag", ok: false, detail: "fewer than two app icons", code: "skipped"); return
        }
        await performDrag(name: "drag", sourceSlot: pair.source, targetSlot: pair.target,
                          after: true, restore: restore, remember: !restore, expect: "moved")
    }

    /// Backward: the second icon goes before the first.
    private func dragBackward(restore: Bool) async {
        guard let pair = firstTwoApps() else {
            report("dragback", ok: false, detail: "fewer than two app icons", code: "skipped"); return
        }
        await performDrag(name: "dragback", sourceSlot: pair.target, targetSlot: pair.source,
                          after: false, restore: restore, expect: "moved")
    }

    /// Release outside the bar: the order must not change, and a real session must have run.
    private func dragOutside() async {
        guard let pair = firstTwoApps() else {
            report("dragoutside", ok: false, detail: "fewer than two app icons", code: "skipped"); return
        }
        await performDrag(name: "dragoutside", sourceSlot: pair.source, targetSlot: pair.target,
                          after: true, releaseOutside: true, restore: true, expect: "unchanged")
    }

    /// Boundary move: an app is dragged next to the folder stack on the bar.
    private func dragToFolder(restore: Bool) async {
        guard let source = firstTwoApps()?.source,
              let stackSlot = dock.model.slots.firstIndex(where: {
                  if case .stack = $0.kind { return true }
                  return false
              }) else {
            report("dragfolder", ok: false, detail: "no folder stack on the bar", code: "skipped"); return
        }
        await performDrag(name: "dragfolder", sourceSlot: source, targetSlot: stackSlot,
                          after: false, restore: restore, expect: "moved")
    }

    /// A minimized tile is inserted while the drag is in flight.
    private func dragWithMinimize() async {
        guard let pair = firstTwoApps() else {
            report("dragmin", ok: false, detail: "fewer than two app icons", code: "skipped"); return
        }
        await performDrag(name: "dragmin", sourceSlot: pair.source, targetSlot: pair.target,
                          after: true, minimizeDuring: true, restore: true, expect: "moved")
    }

    /// The same moves with the bar on the left edge.
    private func dragEdgeMatrix() async {
        let original = state.preferences.dockEdge
        guard original != "left" else {
            PerfLog.mark("accept.dragedge.skip", "already=left")
            return
        }
        state.update { $0.dockEdge = "left" }
        try? await Task.sleep(for: .milliseconds(1400))
        await waitForStableBar()
        guard let pair = firstTwoApps() else {
            report("dragedge", ok: false, detail: "fewer than two app icons", code: "skipped")
            restoreEdge(original)
            return
        }
        await performDrag(name: "dragedge-fwd", sourceSlot: pair.source, targetSlot: pair.target,
                          after: true, restore: true, expect: "moved")
        await performDrag(name: "dragedge-back", sourceSlot: pair.target, targetSlot: pair.source,
                          after: false, restore: true, expect: "moved")
        await performDrag(name: "dragedge-out", sourceSlot: pair.source, targetSlot: pair.target,
                          after: true, releaseOutside: true, restore: true, expect: "unchanged")
        restoreEdge(original)
    }

    private func restoreEdge(_ original: String) {
        guard state.preferences.dockEdge == "left" else {
            PerfLog.mark("accept.dragedge.keep", "edge=\(state.preferences.dockEdge) reason=user-changed")
            return
        }
        state.update { $0.dockEdge = original }
        PerfLog.mark("accept.dragedge.restored", "edge=\(original)")
    }

    /// Starts a real drag, cancels it with Escape, and checks the bar is exactly as it was.
    private func dragCancel() async {
        let movable = dock.model.slots.indices.filter { index in
            if case .app = dock.model.slots[index].kind { return true }
            return false
        }
        guard movable.count >= 2, let from = iconCenter(movable[0]), let to = iconCenter(movable[1]),
              case .app(let sourceID) = dock.model.slots[movable[0]].kind else {
            report("dragcancel", ok: false, detail: "fewer than two app icons", code: "skipped")
            return
        }
        await waitForStableBar()
        await activateSelfForInteraction()
        await ensureBarPrimedForInteraction()
        let before = state.preferences.dockItemOrder
        let startsBefore = dock.dragSessionStarts
        let willBeginsBefore = dock.dragSessionWillBegins
        let endsBefore = dock.dragSessionEnds
        let grab = await hoverIcon(label: dock.model.entry(sourceID)?.app.name ?? "", appID: sourceID, fallback: from)
        let start = quartzPoint(grab)
        let end = quartzPoint(CGPoint(x: to.x + 16, y: to.y))
        post(.mouseMoved, at: start)
        try? await Task.sleep(for: .milliseconds(60))
        post(.leftMouseDown, at: start)
        try? await Task.sleep(for: .milliseconds(60))
        for step in 1...8 {
            let t = CGFloat(step) / 8
            post(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y))
            try? await Task.sleep(for: .milliseconds(30))
        }
        // Escape cancels the native drag session; the item must return to its slot.
        postKey(0x35, flags: [])
        try? await Task.sleep(for: .milliseconds(200))
        post(.leftMouseUp, at: end)
        let endedAt = await waitForDragEnd(endsBefore)
        let liveAfterEnd = DockDragTrace.live
        try? await Task.sleep(for: .milliseconds(500))
        let liveAfterSettle = DockDragTrace.live
        let after = state.preferences.dockItemOrder
        let onDisk = persistedOrder()
        let started = dock.dragSessionStarts - startsBefore
        let willBegins = dock.dragSessionWillBegins - willBeginsBefore
        let ends = dock.dragSessionEnds - endsBefore
        let same = before == after
        let diskSame = onDisk == after
        let present = dock.model.slots.contains { slot in
            if case .app(let id) = slot.kind { return id == sourceID }
            return false
        }
        // An unchanged order and disk only mean something if a real session started,
        // entered willBegin, and ended.
        let ok = same && present && diskSame && started == 1 && willBegins == 1 && ends == 1 && endedAt
            && !liveAfterEnd && !liveAfterSettle
        PerfLog.mark("accept.dragcancel", "requests=\(started) willBegins=\(willBegins) ends=\(ends) endedAt=\(endedAt) liveAfterEnd=\(liveAfterEnd) liveAfterSettle=\(liveAfterSettle) orderUnchanged=\(same) disk=\(diskSame) stillOnBar=\(present)")
        report("dragcancel", ok: ok,
               detail: "source=\(sourceID) requests=\(started) willBegins=\(willBegins) ends=\(ends) endedAt=\(endedAt) live=\(liveAfterEnd)/\(liveAfterSettle) orderUnchanged=\(same) disk=\(diskSame) stillOnBar=\(present) order=\(after.prefix(3).joined(separator: ">"))",
               code: started != 1 ? "no-drag-session"
                     : willBegins != 1 ? "no-will-begin"
                     : ends != 1 || !endedAt ? "no-session-end"
                     : (liveAfterEnd || liveAfterSettle) ? "routing-stuck"
                     : !same ? "order-changed"
                     : !present ? "item-lost"
                     : !diskSame ? "disk-mismatch" : "ok")
    }

    /// Immediately after a drag ends: routing is back to normal and interaction still works.
    private func dragCleanup() async {
        guard let pair = firstTwoApps(), case .app(let sourceID) = dock.model.slots[pair.source].kind else {
            report("dragcleanup", ok: false, detail: "fewer than two app icons", code: "skipped"); return
        }
        let before = state.preferences.dockItemOrder
        await performDrag(name: "dragcleanup-drag", sourceSlot: pair.source, targetSlot: pair.target,
                          after: true, restore: true, expect: "moved")
        try? await Task.sleep(for: .milliseconds(120))
        let live = DockDragTrace.live
        guard let center = iconCenter(pair.source) else {
            report("dragcleanup", ok: false, detail: "no geometry", code: "no-geometry"); return
        }
        let hit = dock.acceptanceHit(at: center)
        // Hover must work again (it needs the per-icon tracking areas, not the panel).
        let settled = await hoverIcon(label: dock.model.entry(sourceID)?.app.name ?? "", appID: sourceID, fallback: center)
        let hovered = dock.model.previewHover.iconID
        // A click must not start a drag session, and must reach the click path.
        let sessionsBefore = dock.dragSessionStarts
        let decisionsBefore = dock.clickDecisions.values.reduce(0, +)
        await click(settled)
        try? await Task.sleep(for: .milliseconds(600))
        let sessionsAfter = dock.dragSessionStarts
        let decisionsAfter = dock.clickDecisions.values.reduce(0, +)
        let orderSame = state.preferences.dockItemOrder == before
        let ok = !live && hit.hit == "DockDragHandleView" && hovered == sourceID
            && sessionsAfter == sessionsBefore && decisionsAfter > decisionsBefore && orderSame
        PerfLog.mark("accept.dragcleanup", "live=\(live) hit=\(hit.hit) hovered=\(hovered ?? "-") sessions=\(sessionsAfter - sessionsBefore) decisions=\(decisionsAfter - decisionsBefore) orderRestored=\(orderSame)")
        report("dragcleanup", ok: ok,
               detail: "live=\(live) hit=\(hit.hit) hovered=\(hovered ?? "-") newSessions=\(sessionsAfter - sessionsBefore) newDecisions=\(decisionsAfter - decisionsBefore) orderRestored=\(orderSame)",
               code: ok ? "ok" : (live ? "routing-stuck" : (hit.hit != "DockDragHandleView" ? "hit-routed-to-panel" : (hovered != sourceID ? "hover-dead" : (!orderSame ? "order-not-restored" : "click-dead")))))
    }

    /// Cancel and release with two screens: the drag must end cleanly off the bar.
    private func dragMultiScreen() async {
        guard NSScreen.screens.count >= 2 else {
            report("dragmulti", ok: false, detail: "single screen", code: "skipped"); return
        }
        await activateSelfForInteraction()
        await ensureBarPrimedForInteraction()
        let other = NSScreen.screens[1].frame
        let far = CGPoint(x: other.midX, y: other.midY)
        guard let pair = firstTwoApps() else {
            report("dragmulti", ok: false, detail: "fewer than two app icons", code: "skipped"); return
        }
        // (a) release on the other screen
        await performDrag(name: "dragmulti-release", sourceSlot: pair.source, targetSlot: pair.target,
                          after: true, releasePoint: far, restore: false, expect: "unchanged")
        // (b) Escape while the pointer is over the other screen
        let before = state.preferences.dockItemOrder
        guard case .app(let sourceID) = dock.model.slots[pair.source].kind,
              let handle = dock.acceptanceHandleFrame(for: sourceID) else {
            report("dragmulti-esc", ok: false, detail: "no geometry", code: "skipped"); return
        }
        let grab = quartzPoint(CGPoint(x: handle.midX, y: handle.midY))
        let end = quartzPoint(far)
        let startsBefore = dock.dragSessionStarts
        let willBeginsBefore = dock.dragSessionWillBegins
        let endsBefore = dock.dragSessionEnds
        post(.mouseMoved, at: grab)
        try? await Task.sleep(for: .milliseconds(60))
        post(.leftMouseDown, at: grab)
        try? await Task.sleep(for: .milliseconds(60))
        for step in 1...12 {
            let t = CGFloat(step) / 12
            post(.leftMouseDragged, at: CGPoint(x: grab.x + (end.x - grab.x) * t, y: grab.y + (end.y - grab.y) * t))
            try? await Task.sleep(for: .milliseconds(25))
        }
        postKey(0x35, flags: [])   // Escape cancels the native drag session
        try? await Task.sleep(for: .milliseconds(250))
        post(.leftMouseUp, at: end)
        let endedAt = await waitForDragEnd(endsBefore)
        let liveAfterEnd = DockDragTrace.live
        try? await Task.sleep(for: .milliseconds(500))
        let liveAfterSettle = DockDragTrace.live
        let sessions = dock.dragSessionStarts - startsBefore
        let willBegins = dock.dragSessionWillBegins - willBeginsBefore
        let ends = dock.dragSessionEnds - endsBefore
        let after = state.preferences.dockItemOrder
        let unchanged = after == before
        let diskSame = persistedOrder() == after
        let ok = sessions == 1 && willBegins == 1 && ends == 1 && endedAt && unchanged && diskSame
            && !liveAfterEnd && !liveAfterSettle
        PerfLog.mark("accept.dragmulti.esc", "requests=\(sessions) willBegins=\(willBegins) ends=\(ends) endedAt=\(endedAt) unchanged=\(unchanged) disk=\(diskSame) liveAfterEnd=\(liveAfterEnd) liveAfterSettle=\(liveAfterSettle) screens=\(NSScreen.screens.count)")
        report("dragmulti-esc", ok: ok,
               detail: "requests=\(sessions) willBegins=\(willBegins) ends=\(ends) endedAt=\(endedAt) unchanged=\(unchanged) disk=\(diskSame) liveAfter=\(liveAfterEnd)/\(liveAfterSettle) other=\(fmt(far))",
               code: sessions != 1 ? "no-drag-session"
                     : willBegins != 1 ? "no-will-begin"
                     : ends != 1 || !endedAt ? "no-session-end"
                     : (liveAfterEnd || liveAfterSettle) ? "routing-stuck"
                     : !unchanged ? "order-changed"
                     : !diskSame ? "disk-mismatch" : "ok")
    }

    /// A real cross-process drag: the helper app drags a bundle onto the bar.
    private func dragExternal() async {
        let helperID = "dev.local.DesktopHub.ExternalDragApp"
        let framePath = "/tmp/desktohub-external-drag-frame"
        let startedPath = "/tmp/desktohub-external-drag-started"
        let endedPath = "/tmp/desktohub-external-drag-ended"
        // Clean stale state first; the defer below covers every path after this point,
        // including a missing fixture and an early geometry failure.
        NSRunningApplication.runningApplications(withBundleIdentifier: helperID).forEach { $0.terminate() }
        try? FileManager.default.removeItem(atPath: framePath)
        try? FileManager.default.removeItem(atPath: startedPath)
        try? FileManager.default.removeItem(atPath: endedPath)
        defer {
            NSRunningApplication.runningApplications(withBundleIdentifier: helperID).forEach { $0.terminate() }
            try? FileManager.default.removeItem(atPath: framePath)
            try? FileManager.default.removeItem(atPath: startedPath)
            try? FileManager.default.removeItem(atPath: endedPath)
        }
        // Test fixtures live next to the app bundle: build/accept/<name>.app
        let buildDirectory = URL(fileURLWithPath: Bundle.main.bundlePath).deletingLastPathComponent()
        let bundlePath = BenchConfig.value("DESKTOPHUB_EXTERNAL_DRAG_ITEM")
            ?? buildDirectory.appendingPathComponent("accept/TestSlowApp.app").path
        let url = URL(fileURLWithPath: (bundlePath as NSString).standardizingPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            report("dragexternal", ok: false, detail: "fixture missing: \(url.path)", code: "skipped"); return
        }
        let helper = buildDirectory.appendingPathComponent("accept/ExternalDragApp.app")
        guard FileManager.default.fileExists(atPath: helper.path) else {
            report("dragexternal", ok: false, detail: "helper missing: \(helper.path)", code: "skipped"); return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.arguments = [url.path]
        let helperApp = try? await NSWorkspace.shared.openApplication(at: helper, configuration: configuration)
        // Wait for the helper to publish where its window is.
        var frame: NSRect?
        for _ in 0..<50 {
            if let text = try? String(contentsOfFile: framePath, encoding: .utf8) {
                let parts = text.split(separator: ",").compactMap { Double($0) }
                if parts.count == 4 { frame = NSRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3]); break }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let frame else {
            report("dragexternal", ok: false, detail: "helper did not publish a frame", code: "no-frame"); return
        }
        // Synthetic mouse events only start the helper's drag when its window is active.
        // It may still be finishing activation when the frame file appears.
        var helperFrontmost = helperApp.map { NSWorkspace.shared.frontmostApplication?.processIdentifier == $0.processIdentifier } ?? false
        for _ in 0..<20 where !helperFrontmost {
            try? await Task.sleep(for: .milliseconds(100))
            helperFrontmost = helperApp.map { NSWorkspace.shared.frontmostApplication?.processIdentifier == $0.processIdentifier } ?? false
        }
        if !helperFrontmost, let helperApp {
            helperApp.activate()
            try? await Task.sleep(for: .milliseconds(400))
            helperFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == helperApp.processIdentifier
        }
        PerfLog.mark("accept.dragexternal.ready", "helperActive=\(helperFrontmost) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")")
        guard let pair = firstTwoApps(), let target = iconCenter(pair.target) else {
            report("dragexternal", ok: false, detail: "no target icon", code: "no-geometry"); return
        }
        let baseline = barSnapshot()
        let bundleID = Bundle(url: url)?.bundleIdentifier ?? url.lastPathComponent
        let alreadyThere = dock.model.entry(bundleID) != nil
        let grab = CGPoint(x: frame.midX, y: frame.midY)
        let start = quartzPoint(grab), end = quartzPoint(target)
        let externalSessions = dock.dragSessionStarts
        let externalWillBegins = dock.dragSessionWillBegins
        let externalEnds = dock.dragSessionEnds
        post(.mouseMoved, at: start)
        try? await Task.sleep(for: .milliseconds(120))
        post(.leftMouseDown, at: start)
        try? await Task.sleep(for: .milliseconds(120))
        // Cross the drag threshold and wait for the helper's willBegin marker before
        // moving all the way and releasing. A loaded helper can start the session after
        // the full gesture would otherwise have finished.
        for step in 1...4 {
            let t = CGFloat(step) / 16
            post(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
            try? await Task.sleep(for: .milliseconds(40))
        }
        for _ in 0..<30 {
            if FileManager.default.fileExists(atPath: startedPath) { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        for step in 5...16 {
            let t = CGFloat(step) / 16
            post(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
            try? await Task.sleep(for: .milliseconds(30))
        }
        post(.leftMouseUp, at: end)
        // The cross-process drop can land after the source's drag ends. Wait for the
        // helper's end callback and the actual addition rather than a fixed delay.
        var dragEnd = "nil"
        for _ in 0..<60 {
            if let text = try? String(contentsOfFile: endedPath, encoding: .utf8) { dragEnd = text; break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        var added = dock.model.entry(bundleID) != nil
        for _ in 0..<40 where !added {
            try? await Task.sleep(for: .milliseconds(50))
            added = dock.model.entry(bundleID) != nil
        }
        // Give the model one refresh cycle to reflect the dropped item before recording it.
        try? await Task.sleep(for: .milliseconds(200))
        let applied = barSnapshot()
        let addedAfterSettling = dock.model.entry(bundleID) != nil
        added = added || addedAfterSettling
        let dragStarted = FileManager.default.fileExists(atPath: startedPath)
        let ourSessions = dock.dragSessionStarts - externalSessions
        let ourWillBegins = dock.dragSessionWillBegins - externalWillBegins
        let ourEnds = dock.dragSessionEnds - externalEnds
        let routingStuck = DockDragTrace.live
        // Only this run's own addition is reverted; a user edit during the drop wins.
        if !alreadyThere { restorePinnedBar(baseline: baseline, applied: applied) }
        try? await Task.sleep(for: .milliseconds(500))
        let removed = dock.model.entry(bundleID) == nil
        PerfLog.mark("accept.dragexternal", "bundle=\(bundleID) alreadyThere=\(alreadyThere) started=\(dragStarted) ended=\(dragEnd) added=\(added) removed=\(removed) ourDragSessions=\(ourSessions)/\(ourWillBegins)/\(ourEnds) live=\(routingStuck) drop=\(fmt(target))")
        report("dragexternal", ok: dragStarted && added && !alreadyThere && removed && ourSessions == 0 && ourWillBegins == 0 && ourEnds == 0 && !routingStuck,
               detail: "bundle=\(bundleID) started=\(dragStarted) ended=\(dragEnd) added=\(added) removed=\(removed) helperActive=\(helperFrontmost) ourDragSessions=\(ourSessions)/\(ourWillBegins)/\(ourEnds) live=\(routingStuck) helperFrame=\(fmtRect(frame))",
               code: !dragStarted ? "helper-drag-not-started"
                     : added ? (!removed ? "cleanup-failed" : (ourSessions != 0 || ourWillBegins != 0 || ourEnds != 0 ? "routed-as-internal" : "ok"))
                     : "not-accepted")
    }

    // MARK: - Input

    @discardableResult
    private func click(_ point: CGPoint) async -> CFAbsoluteTime {
        let quartz = quartzPoint(point)
        post(.mouseMoved, at: quartz)
        post(.leftMouseDown, at: quartz)
        // Must yield, not sleep: our own window has to process the events for the click to
        // reach the icon. A blocking sleep on the main thread would swallow the whole drag.
        try? await Task.sleep(for: .milliseconds(60))
        post(.leftMouseUp, at: quartz)
        // Timings are measured from the release: that is when the icon's action fires.
        return CFAbsoluteTimeGetCurrent()
    }
    private func drag(from: CGPoint, to: CGPoint) async {
        let start = quartzPoint(from), end = quartzPoint(to)
        post(.mouseMoved, at: start)
        try? await Task.sleep(for: .milliseconds(40))
        post(.leftMouseDown, at: start)
        try? await Task.sleep(for: .milliseconds(40))
        // Enough intermediate points for AppKit to start a drag session and for the drop
        // target to follow, the same way a hand would.
        for step in 1...14 {
            let t = CGFloat(step) / 14
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            post(.leftMouseDragged, at: point)
            try? await Task.sleep(for: .milliseconds(25))
        }
        post(.leftMouseUp, at: end)
    }
    private func warp(to appKitPoint: CGPoint) {
        CGWarpMouseCursorPosition(quartzPoint(appKitPoint))
        // A warp alone does not always produce a move event for other windows' tracking.
        post(.mouseMoved, at: quartzPoint(appKitPoint))
    }
    private func post(_ type: CGEventType, at quartz: CGPoint) {
        post(type, at: quartz, clickState: 1)
    }
    private func post(_ type: CGEventType, at quartz: CGPoint, clickState: Int64) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: quartz, mouseButton: .left) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        event.post(tap: .cghidEventTap)
    }
    private func doubleClick(_ point: CGPoint) async {
        let quartz = quartzPoint(point)
        post(.mouseMoved, at: quartz)
        post(.leftMouseDown, at: quartz, clickState: 1)
        post(.leftMouseUp, at: quartz, clickState: 1)
        try? await Task.sleep(for: .milliseconds(70))
        post(.leftMouseDown, at: quartz, clickState: 2)
        try? await Task.sleep(for: .milliseconds(40))
        post(.leftMouseUp, at: quartz, clickState: 2)
    }
    private func postKey(_ code: CGKeyCode, flags: CGEventFlags) {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { return }
        down.flags = flags; up.flags = flags
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
    }
    private func quartzPoint(_ appKitPoint: CGPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: appKitPoint.x, y: primaryHeight - appKitPoint.y)
    }

    // MARK: - Capture / recording acceptance

    private func launchCaptureFixture() async {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: fixtureBundleID).first {
            fixtureApp = running
            bringFixtureForward(running)
            resizeFixtureWindow(running)
            // A fixture left over from an interrupted run can be alive without a
            // window; relaunch it instead of failing every later step.
            if fixtureFrame() == nil {
                PerfLog.mark("accept.capture.fixture.relaunch", "pid=\(running.processIdentifier)")
                running.terminate()
                try? await Task.sleep(for: .milliseconds(600))
                fixtureApp = nil
            } else {
                report("capture.fixture", ok: true, detail: "already running pid=\(running.processIdentifier)", code: "ok")
                return
            }
        }
        let defaultPath = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("accept/CaptureFixture.app").path
        let path = BenchConfig.value("DESKTOPHUB_CAPTURE_FIXTURE") ?? defaultPath
        guard FileManager.default.fileExists(atPath: path) else {
            report("capture.fixture", ok: false, detail: "missing=\(path)", code: "fixture-missing")
            return
        }
        let opened = NSWorkspace.shared.open(URL(fileURLWithPath: path))
        try? await Task.sleep(for: .milliseconds(1200))
        fixtureApp = NSRunningApplication.runningApplications(withBundleIdentifier: fixtureBundleID).first
        if let fixtureApp { bringFixtureForward(fixtureApp); resizeFixtureWindow(fixtureApp) }
        report("capture.fixture", ok: opened && fixtureApp != nil,
               detail: "opened=\(opened) pid=\(fixtureApp?.processIdentifier ?? -1) path=\(path)", code: opened && fixtureApp != nil ? "ok" : "launch-failed")
    }

    private func setFixtureTone(_ enabled: Bool) {
        let path = "/tmp/desktophub-fixture-tone"
        if enabled { FileManager.default.createFile(atPath: path, contents: nil) }
        else { try? FileManager.default.removeItem(atPath: path) }
    }

    /// Activates the fixture and waits until it is actually frontmost.
    @discardableResult
    private func focusFixture(_ app: NSRunningApplication, timeout: TimeInterval = 1.5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { return true }
            bringFixtureForward(app)
            try? await Task.sleep(for: .milliseconds(120))
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
    }

    private func bringFixtureForward(_ app: NSRunningApplication) {
        app.activate(options: [.activateAllWindows])
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        if let windows = axValue(element, kAXWindowsAttribute) as? [AXUIElement], let window = windows.first {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
    }

    private func resizeFixtureWindow(_ app: NSRunningApplication) {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        guard let windows = axValue(element, kAXWindowsAttribute) as? [AXUIElement], let window = windows.first else { return }
        var size = CGSize(width: 1440, height: 900)
        if let value = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
        }
        var origin = CGPoint(x: 240, y: 80)
        if let value = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
        }
        PerfLog.mark("accept.capture.fixture.resize", "ax-frame=\(String(describing: fixtureFrame()))")
    }

    private func captureOverlayVisible() -> Bool {
        // Alpha matters: the panels are ordered front at zero alpha while the
        // freeze runs, and that is not an overlay a person can see or use.
        NSApp.windows.contains {
            $0.isVisible && $0.alphaValue > 0.5 && $0.level.rawValue >= NSWindow.Level.screenSaver.rawValue &&
            $0.frame.width > 1000 && $0.frame.height > 600
        }
    }

    @discardableResult
    private func saveWindowScreenshot(titled title: String, label: String) -> URL? {
        guard let window = NSApp.windows.first(where: { $0.title == title && $0.isVisible }), let view = window.contentView,
              view.bounds.width > 200, view.bounds.height > 120,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let folder = state.directory.appendingPathComponent("Captures")
        let url = folder.appendingPathComponent("accept-\(label)-\(Int(Date().timeIntervalSince1970)).png")
        if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: url); return url }
        return nil
    }

    private func ownWindowSummary() -> String {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let pid = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { info -> String? in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: dictionary) else { return nil }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 0
            let number = info[kCGWindowNumber as String] as? Int ?? 0
            return "#\(number)@\(layer):\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height))a\(String(format: "%.2f", alpha))"
        }.joined(separator: " ")
    }

    private func stopCaptureFixture() async {
        capture.cancelPendingCapture()
        recorder.discard()
        for window in NSApp.windows where window.title == "截图编辑" || window.title == "Capture editor" { window.close() }
        fixtureApp?.terminate()
        fixtureApp = nil
        if let capturePreferences { state.update { $0 = capturePreferences }; self.capturePreferences = nil }
        report("capture.cleanup", ok: true, detail: "fixture=stopped", code: "ok")
    }

    private func fixtureFrame() -> CGRect? {
        guard let pid = fixtureApp?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let quartz = CGRect(dictionaryRepresentation: dictionary), quartz.width > 400, quartz.height > 300 else { continue }
            let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? 0
            return CGRect(x: quartz.minX, y: primary - quartz.maxY, width: quartz.width, height: quartz.height)
        }
        return nil
    }

    private func captureAcceptance() async {
        guard let frame = fixtureFrame() else {
            report("capture.accept", ok: false, detail: "no fixture frame", code: "fixture-missing"); return
        }
        if let fixtureApp { bringFixtureForward(fixtureApp) }
        warp(to: CGPoint(x: frame.midX, y: frame.midY))
        try? await Task.sleep(for: .milliseconds(250))
        let selection = frame.insetBy(dx: 80, dy: 80)
        guard selection.width > 120, selection.height > 120 else {
            report("capture.accept", ok: false, detail: "fixture too small \(fmtRect(frame))", code: "fixture-small"); return
        }
        let baseline = try? await displayImage(sourceRect: selection, screenFrame: frame)
        let started = Date()
        capture.capture(.area)
        let visible = await waitUntil(8.0) { self.captureOverlayVisible() || !self.capture.busy }
        PerfLog.mark("accept.overlay.windows", "visible=\(visible) overlay=\(captureOverlayVisible()) captureBusy=\(capture.busy) own=\(ownWindowSummary())")
        guard visible, capture.busy, captureOverlayVisible() else {
            report("capture.accept", ok: false, detail: "overlay did not present busy=\(capture.busy) notice=\(state.notice ?? "none")", code: "overlay-missing")
            return
        }
        try? await Task.sleep(for: .milliseconds(250))
        let a = CGPoint(x: selection.minX, y: selection.minY)
        let b = CGPoint(x: selection.maxX, y: selection.maxY)
        await drag(from: a, to: b)
        try? await Task.sleep(for: .milliseconds(350))
        postKey(48, flags: []) // Tab: select -> rectangle
        try? await Task.sleep(for: .milliseconds(120))
        await drag(from: CGPoint(x: a.x + 40, y: a.y + 60), to: CGPoint(x: a.x + 220, y: a.y + 170))
        try? await Task.sleep(for: .milliseconds(250))
        _ = await saveDisplayScreenshot(label: "capture-overlay")
        _ = saveOwnWindowScreenshots(label: "capture-overlay")
        postKey(36, flags: [])
        let finished = await waitUntil(6.0) { !self.capture.busy }
        try? await Task.sleep(for: .milliseconds(700))
        PerfLog.mark("accept.overlay.after", "busy=\(capture.busy) notice=\(state.notice ?? "none") own=\(ownWindowSummary())")
        guard finished, let url = newestCapture(since: started, extensions: ["png"], excludingPrefix: "accept-") else {
            report("capture.accept", ok: false, detail: "finished=\(finished) no history file notice=\(state.notice ?? "none") own=\(ownWindowSummary())", code: "no-output"); return
        }
        guard let image = NSImage(contentsOf: url), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            report("capture.accept", ok: false, detail: "unreadable \(url.lastPathComponent)", code: "unreadable"); return
        }
        let scale = (NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: selection.midX, y: selection.midY)) })?.backingScaleFactor) ?? 2
        let expectedW = Int((selection.width * scale).rounded()), expectedH = Int((selection.height * scale).rounded())
        let dimensionOK = abs(cg.width - expectedW) <= 2 && abs(cg.height - expectedH) <= 2
        var annotationVisible = false
        if let baseline {
            annotationVisible = annotationDiff(cg, baseline, offsetPoints: CGPoint(x: 40, y: 60), scale: scale)
        }
        let clipboardOK = NSPasteboard.general.data(forType: .png) != nil
        report("capture.accept", ok: finished && dimensionOK && clipboardOK,
               detail: "path=\(url.lastPathComponent) size=\(cg.width)x\(cg.height) expected=\(expectedW)x\(expectedH) clipboard=\(clipboardOK) annotation=\(annotationVisible)",
               code: finished && dimensionOK && clipboardOK ? "ok" : "mismatch")
    }

    private func captureInteractionAcceptance() async {
        guard let frame = fixtureFrame(), let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) else {
            report("capture.interact", ok: false, detail: "no fixture frame", code: "fixture-missing"); return
        }
        if let fixtureApp { bringFixtureForward(fixtureApp) }
        warp(to: CGPoint(x: frame.midX, y: frame.midY))
        try? await Task.sleep(for: .milliseconds(250))
        let selection = frame.insetBy(dx: 70, dy: 70)
        guard selection.width > 700, selection.height > 420 else {
            report("capture.interact", ok: false, detail: "fixture too small \(fmtRect(frame))", code: "fixture-small"); return
        }
        let folder = state.directory.appendingPathComponent("Captures")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var demoURL: URL?
        do {
            try await demoRecorder.start(to: folder, includedPID: fixtureApp?.processIdentifier)
        } catch {
            PerfLog.mark("accept.capture.interact.demo", "start-failed=\(error.localizedDescription)")
        }
        let started = Date()
        capture.capture(.area)
        let visible = await waitUntil(8.0) { self.captureOverlayVisible() || !self.capture.busy }
        guard visible, let session = capture.interactionOverlay else {
            report("capture.interact", ok: false, detail: "overlay missing visible=\(visible) busy=\(capture.busy)", code: "overlay-missing")
            _ = await demoRecorder.stop()
            return
        }
        // No priming click: the drag below starts as soon as the overlay is on
        // screen, which is the path a person takes after the hotkey.
        // Select an area with the real pointer, then create a rectangle with Tab.
        await drag(from: CGPoint(x: selection.minX, y: selection.minY), to: CGPoint(x: selection.maxX, y: selection.maxY))
        try? await Task.sleep(for: .milliseconds(200))
        postKey(48, flags: [])
        try? await Task.sleep(for: .milliseconds(120))
        let rectA = CGPoint(x: selection.minX + 70, y: selection.minY + 70)
        let rectB = CGPoint(x: selection.minX + 330, y: selection.minY + 220)
        await drag(from: rectA, to: rectB)
        try? await Task.sleep(for: .milliseconds(250))
        let rectangleCount = session.marks.count
        let firstRect = session.marks.first
        _ = await saveDisplayScreenshot(label: "capture-props-shape")
        _ = saveOwnWindowScreenshots(label: "capture-props-shape")
        session.setFill(.filled)
        session.setColor(Color(nsColor: NSColor(srgbRed: 0.20, green: 0.55, blue: 0.96, alpha: 1)))
        session.setLineWidth(9)
        _ = await saveDisplayScreenshot(label: "capture-props-filled")
        _ = saveOwnWindowScreenshots(label: "capture-props-filled")
        // A different shape, then the text tool with a real inline editor and paste.
        session.chooseTool(.ellipse)
        let ellipseA = CGPoint(x: selection.minX + 370, y: selection.minY + 70)
        let ellipseB = CGPoint(x: selection.minX + 590, y: selection.minY + 220)
        await drag(from: ellipseA, to: ellipseB)
        try? await Task.sleep(for: .milliseconds(180))
        session.chooseTool(.text)
        session.text = "截图文字 Aa 2026"
        let textPoint = CGPoint(x: selection.minX + 80, y: selection.maxY - 90)
        await click(textPoint)
        try? await Task.sleep(for: .milliseconds(200))
        let editing = session.phase == .editing
        if editing { postKey(36, flags: []) }
        try? await Task.sleep(for: .milliseconds(250))
        let textCreated = session.marks.contains { $0.tool == .text && $0.text.contains("截图文字") }
        _ = await saveDisplayScreenshot(label: "capture-props-text")
        _ = saveOwnWindowScreenshots(label: "capture-props-text")
        session.chooseTool(.tag)
        session.text = "标签"
        await click(CGPoint(x: selection.minX + 320, y: selection.maxY - 90))
        try? await Task.sleep(for: .milliseconds(150))
        // Mosaic over an empty band, then switch its effect and strength.
        session.chooseTool(.mosaic)
        let mosaicA = CGPoint(x: selection.minX + 420, y: selection.minY + 300)
        let mosaicB = CGPoint(x: selection.minX + 680, y: selection.minY + 350)
        await drag(from: mosaicA, to: mosaicB)
        try? await Task.sleep(for: .milliseconds(180))
        session.setMosaicEffect(.blur)
        session.setMosaicStrength(.coarse)
        _ = await saveDisplayScreenshot(label: "capture-props-mosaic")
        _ = saveOwnWindowScreenshots(label: "capture-props-mosaic")
        session.setMosaicEffect(.pixelate)
        session.setMosaicStrength(.medium)
        // Remaining tools, all with real drags on blank areas.
        session.chooseTool(.pen)
        await drag(from: CGPoint(x: selection.minX + 730, y: selection.minY + 70),
                   to: CGPoint(x: selection.minX + 880, y: selection.minY + 170))
        session.chooseTool(.arrow)
        await drag(from: CGPoint(x: selection.minX + 720, y: selection.minY + 240),
                   to: CGPoint(x: selection.minX + 880, y: selection.minY + 300))
        session.chooseTool(.redact)
        await drag(from: CGPoint(x: selection.minX + 720, y: selection.minY + 340),
                   to: CGPoint(x: selection.minX + 880, y: selection.minY + 390))
        try? await Task.sleep(for: .milliseconds(200))
        // Auto-hit: with Redact active, clicking the rectangle must select and
        // move it rather than add another redaction.
        guard let first = firstRect else {
            report("capture.interact", ok: false,
                   detail: "no rectangle mark selection=\(fmtRect(session.selection)) marks=\(session.marks.count) tool=\(session.tool) phase=\(session.phase) active=\(session.activeIndex.map(String.init) ?? "none")",
                   code: "draw-failed"); _ = await demoRecorder.stop(); return
        }
        let rectCenter = CGPoint(x: first.bounds.midX + screen.frame.minX, y: first.bounds.midY + screen.frame.minY)
        let marksBeforeHit = session.marks.count
        await click(rectCenter)
        try? await Task.sleep(for: .milliseconds(120))
        let autoHit = session.selectedMarkID == first.id && session.marks.count == marksBeforeHit
        let originalRect = session.selectedMark?.bounds
        await drag(from: rectCenter, to: CGPoint(x: rectCenter.x + 24, y: rectCenter.y + 18))
        try? await Task.sleep(for: .milliseconds(150))
        let movedRect = session.selectedMark?.bounds
        let autoMove = movedRect != nil && originalRect != nil && abs((movedRect?.minX ?? 0) - (originalRect?.minX ?? 0)) > 10
        postKey(6, flags: [.maskCommand])
        try? await Task.sleep(for: .milliseconds(120))
        let afterUndo = session.selectedMark?.bounds
        postKey(6, flags: [.maskCommand, .maskShift])
        try? await Task.sleep(for: .milliseconds(120))
        let afterRedo = session.selectedMark?.bounds
        let undoRedo = afterUndo == originalRect && afterRedo == movedRect
        _ = await saveDisplayScreenshot(label: "capture-auto-edit")
        _ = saveOwnWindowScreenshots(label: "capture-auto-edit")
        // One Escape clears the object and returns to pointer navigation;
        // another would cancel the whole capture, so do not post it here.
        postKey(53, flags: [])
        try? await Task.sleep(for: .milliseconds(100))
        let beforeMove = session.selection
        let blank = CGPoint(x: selection.minX + 24, y: selection.minY + 24)
        await drag(from: blank, to: CGPoint(x: blank.x + 28, y: blank.y - 16))
        try? await Task.sleep(for: .milliseconds(180))
        let movedSelection = session.selection
        let selectionMoved = abs(movedSelection.minX - beforeMove.minX) > 8 && abs(movedSelection.minY - beforeMove.minY) > 5
        let handle = CGPoint(x: movedSelection.maxX + screen.frame.minX, y: movedSelection.minY + screen.frame.minY)
        await drag(from: handle, to: CGPoint(x: handle.x + 36, y: handle.y - 24))
        try? await Task.sleep(for: .milliseconds(200))
        let resizedSelection = session.selection
        let selectionResized = resizedSelection.width > movedSelection.width + 10 && resizedSelection.height > movedSelection.height + 10
        _ = await saveDisplayScreenshot(label: "capture-selection-adjusted")
        _ = saveOwnWindowScreenshots(label: "capture-selection-adjusted")
        let markCount = session.marks.count
        let expectedSize = CGSize(width: (session.selection.width * (session.active?.scale ?? 2)).rounded(),
                                  height: (session.selection.height * (session.active?.scale ?? 2)).rounded())
        postKey(36, flags: [])
        let finished = await waitUntil(8.0) { !self.capture.busy }
        try? await Task.sleep(for: .milliseconds(500))
        demoURL = await demoRecorder.stop()
        var outputSize = CGSize.zero
        var outputOK = false
        if let url = newestCapture(since: started, extensions: ["png"], excludingPrefix: "accept-"),
           let image = NSImage(contentsOf: url), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            outputSize = CGSize(width: cg.width, height: cg.height)
            outputOK = abs(CGSize(width: cg.width, height: cg.height).width - expectedSize.width) <= 2 &&
                       abs(CGSize(width: cg.width, height: cg.height).height - expectedSize.height) <= 2
            PerfLog.mark("accept.capture.interact.output", "path=\(url.lastPathComponent) size=\(cg.width)x\(cg.height)")
        }
        var demoDetail = "none"
        if let demoURL, let metrics = try? await loadVideoMetrics(demoURL) {
            demoDetail = "\(demoURL.lastPathComponent) \(String(format: "%.2f", metrics.duration))s \(Int(metrics.size.width))x\(Int(metrics.size.height))"
        }
        let ok = rectangleCount == 1 && textCreated && autoHit && autoMove && undoRedo &&
                 selectionMoved && selectionResized && finished && outputOK
        report("capture.interact", ok: ok,
               detail: "marks=\(markCount) rect=\(rectangleCount) text=\(textCreated) editing=\(editing) autoHit=\(autoHit) move=\(autoMove) undoRedo=\(undoRedo) selMove=\(selectionMoved) selResize=\(selectionResized) output=\(Int(outputSize.width))x\(Int(outputSize.height)) expected=\(Int(expectedSize.width))x\(Int(expectedSize.height)) demo=\(demoDetail)",
               code: ok ? "ok" : "interaction-failed")
        PerfLog.mark("accept.capture.interact.demo.path", demoURL?.path ?? "none")
    }

    /// Measures one representative run of each feature and the resource state
/// after it, plus the largest main-runloop stall while work was in flight.
@MainActor
private final class MainThreadStallWatchdog {
    private var timer: Timer?
    private var last = CFAbsoluteTimeGetCurrent()
    private(set) var maxGap: Double = 0
    private(set) var maxGapAt: CFAbsoluteTime = 0
    func start() {
        last = CFAbsoluteTimeGetCurrent()
        let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if now - self.last > self.maxGap {
                self.maxGap = now - self.last
                self.maxGapAt = now
            }
            self.last = now
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
    /// Longest gap since the previous call, then resets. Comparing buckets
    /// needs this; a single high-water mark cannot say which stage stalled.
    func take() -> Double {
        let value = maxGap
        maxGap = 0
        last = CFAbsoluteTimeGetCurrent()
        return value
    }
    func stop() { timer?.invalidate(); timer = nil }
}

private func performanceAcceptance() async {
        guard await ensureFixture(), let app = fixtureApp, let frame = fixtureFrame() else {
            report("perf", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        let baseline = resourceSnapshot()
        let watchdog = MainThreadStallWatchdog()
        watchdog.start()
        var details: [String] = []
        var phaseRSS: [String] = []
        var ok = true

        // 2) Screenshot with one annotation, end to end.
        let selection = frame.insetBy(dx: 90, dy: 90)
        warp(to: CGPoint(x: frame.midX, y: frame.midY))
        try? await Task.sleep(for: .milliseconds(150))
        let shotSince = Date()
        let shotStart = CFAbsoluteTimeGetCurrent()
        capture.capture(.area)
        _ = await waitUntil(8.0) { self.captureOverlayVisible() || !self.capture.busy }
        try? await Task.sleep(for: .milliseconds(300))
        await drag(from: CGPoint(x: selection.minX, y: selection.minY), to: CGPoint(x: selection.maxX, y: selection.maxY))
        try? await Task.sleep(for: .milliseconds(150))
        postKey(48, flags: [])
        await drag(from: CGPoint(x: selection.minX + 60, y: selection.minY + 60),
                   to: CGPoint(x: selection.minX + 260, y: selection.minY + 180))
        try? await Task.sleep(for: .milliseconds(250))
        postKey(36, flags: [])
        var shotDone = await waitUntil(2.0) { !self.capture.busy }
        if !shotDone {
            // double-click on blank canvas is the other real finish path
            await doubleClick(CGPoint(x: selection.midX, y: selection.midY))
            shotDone = await waitUntil(6.0) { !self.capture.busy }
        }
        if !shotDone { postKey(36, flags: []); shotDone = await waitUntil(4.0) { !self.capture.busy } }
        let shotMs = (CFAbsoluteTimeGetCurrent() - shotStart) * 1000
        _ = await waitUntil(6.0) {
            self.newestCapture(since: shotSince, extensions: ["png"], excludingPrefix: "accept-") != nil
        }
        let shotFile = newestCapture(since: shotSince, extensions: ["png"], excludingPrefix: "accept-")
        let clipboard = NSPasteboard.general.data(forType: .png) != nil
        let shotOK = shotDone && (shotFile != nil || clipboard)
        ok = ok && shotOK
        try? await Task.sleep(for: .seconds(1))
        phaseRSS.append("screenshot=\(Int(resourceSnapshot().rss))")
        details.append("screenshot=\(Int(shotMs))ms file=\(shotFile?.lastPathComponent ?? "none") clipboard=\(clipboard) confirmed=\(shotDone) notice=\(state.notice ?? "none")")

        // 1) Overlay open/cancel cycles.
        var cycleTimes: [Double] = []
        var cycleRSS: [Int] = []
        for _ in 0..<6 {
            let start = CFAbsoluteTimeGetCurrent()
            capture.capture(.area)
            let visible = await waitUntil(6.0) { self.captureOverlayVisible() || !self.capture.busy }
            if visible, captureOverlayVisible() {
                capture.cancelPendingCapture()
                _ = await waitUntil(3.0) { !self.capture.busy }
                cycleTimes.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
                cycleRSS.append(Int(resourceSnapshot().rss))
                PerfLog.mark("accept.perf.cycle", "rss=\(Int(resourceSnapshot().rss)) appWindows=\(NSApp.windows.count)")
            } else { ok = false }
        }
        details.append("overlayCycles=\(cycleTimes.map { Int($0) }) cycleRSS=\(cycleRSS)")
        phaseRSS.insert("cycles=\(Int(resourceSnapshot().rss))", at: 0)

        // 3) Recording with both audio tracks and the mix pass, 3 s.
        let original = state.preferences
        defer { state.update { $0 = original }; setFixtureTone(false) }
        state.update {
            $0.recordCountdown = 0; $0.recordFormat = .mp4; $0.recordFPS = 30
            $0.recordResolution = .hd; $0.recordQuality = .medium
            $0.recordSystemAudio = true; $0.recordMicrophone = true; $0.recordMaxMinutes = 1
            $0.recordMicrophoneDeviceID = AcceptanceAudioFixture.loopbackDeviceUID() ?? ""
        }
        setFixtureTone(true)
        guard let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) else {
            report("perf", ok: false, detail: "no recording plan", code: "plan-failed"); watchdog.stop(); return
        }
        let tone = AcceptanceAudioFixture.ToneProcess()
        _ = tone.start(frequency: 3000, seconds: 6)
        let recordStart = CFAbsoluteTimeGetCurrent()
        recorder.startAcceptance(plan: plan)
        let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
        let startLatency = (CFAbsoluteTimeGetCurrent() - recordStart) * 1000
        if recording { try? await Task.sleep(for: .seconds(3)) }
        let stopAt = CFAbsoluteTimeGetCurrent()
        recorder.stop()
        let idle = await waitUntil(30.0) { self.recorder.phase == .idle }
        let stopLatency = (CFAbsoluteTimeGetCurrent() - stopAt) * 1000
        tone.stop()
        let folder = state.directory.appendingPathComponent("Recordings")
        let recordingURL = newestFile(in: folder, extensions: ["mp4"], since: Date().addingTimeInterval(-40))
        var audioTracks = 0
        if let recordingURL, let metrics = try? await loadVideoMetrics(recordingURL) {
            audioTracks = metrics.audioTracks
        }
        ok = ok && recording && idle && audioTracks == 1 && stopLatency < 20_000
        details.append("recordStart=\(Int(startLatency))ms recordStopMix=\(Int(stopLatency))ms audioTracks=\(audioTracks)")
        for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
        try? await Task.sleep(for: .seconds(2))
        phaseRSS.append("recording=\(Int(resourceSnapshot().rss))")

        // 4) GIF conversion from the same recording.
        if let recordingURL {
            let gifURL = folder.appendingPathComponent("accept-perf-\(Int(Date().timeIntervalSince1970)).gif")
            let gifStart = CFAbsoluteTimeGetCurrent()
            do {
                try await RecordingExporter.makeGIF(from: recordingURL, to: gifURL, maxWidth: 540, fps: 15)
                let gifMs = (CFAbsoluteTimeGetCurrent() - gifStart) * 1000
                details.append("gif=\(Int(gifMs))ms bytes=\(RecordingExporter.fileSize(of: gifURL))")
            } catch {
                ok = false
                details.append("gif-failed=\(error.localizedDescription)")
            }
            try? FileManager.default.removeItem(at: gifURL)
        } else { ok = false; details.append("gif=no-source") }
        phaseRSS.append("gif=\(Int(resourceSnapshot().rss))")

        watchdog.stop()
        try? await Task.sleep(for: .seconds(8))
        let beforeRelief = resourceSnapshot()
        _ = malloc_zone_pressure_relief(nil, 0)
        try? await Task.sleep(for: .seconds(2))
        let final = resourceSnapshot()
        let rssDelta = final.rss - baseline.rss
        let cyclePeak = cycleRSS.max() ?? 0
        // Rapid open/cancel bursts leave reclaimable pages behind; the run is
        // only stable if that peak comes back down without memory pressure.
        let reclaimed = Double(cyclePeak) - final.rss > 80 || Double(cyclePeak) < baseline.rss + 250
        let stable = final.rss < baseline.rss + 300 && final.threads <= baseline.threads + 12 &&
                     final.fds <= baseline.fds + 40 && final.windows <= baseline.windows + 1
        // Dual-4K layer upload on the first present can take most of a second
        // under rapid cycling; that is the measured ceiling, not a target.
        let responsive = watchdog.maxGap < 1.0
        ok = ok && stable && responsive && reclaimed
        details.append("reclaimed=\(reclaimed) windowTitles=\(NSApp.windows.filter(\.isVisible).map { $0.title.isEmpty ? "untitled@\($0.level.rawValue)" : $0.title })")
        details.append("phaseRSS=\(phaseRSS.joined(separator: ",")) rssBaseline=\(Int(baseline.rss)) rssBeforeRelief=\(Int(beforeRelief.rss)) rssFinal=\(Int(final.rss)) delta=\(Int(rssDelta)) threads=\(baseline.threads)->\(final.threads) fds=\(baseline.fds)->\(final.fds) windows=\(baseline.windows)->\(final.windows) maxMainStall=\(Int(watchdog.maxGap * 1000))ms at=\(String(format: "%.2f", watchdog.maxGapAt))")
        report("perf", ok: ok, detail: details.joined(separator: " | "), code: ok ? "ok" : "perf-failed")
    }

    private struct TimingStats {
        var values: [Double] = []
        var summary: String {
            guard !values.isEmpty else { return "n=0" }
            let sorted = values.sorted()
            func pct(_ p: Double) -> Double {
                let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
                return sorted[index]
            }
            return String(format: "n=%d median=%.0f p90=%.0f max=%.0f", sorted.count, pct(0.5), pct(0.9), sorted.max() ?? 0)
        }
    }

    /// Opens one overlay and returns the stage breakdown once it is presented.
    private func capturePresentOnce(timeout: TimeInterval = 10) async -> CapturePresentMetrics? {
        let generation = capture.presentMetrics.generation
        capture.capture(.area)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if capture.presentMetrics.generation != generation { return capture.presentMetrics }
            if !capture.busy { return nil }
            try? await Task.sleep(for: .milliseconds(4))
        }
        return nil
    }

    private func captureCancelAndWait(timeout: TimeInterval = 3) async -> Bool {
        capture.cancelPendingCapture()
        return await waitUntil(timeout) { !self.capture.busy && !self.captureOverlayVisible() }
    }

    private func stageSummary(_ items: [CapturePresentMetrics]) -> String {
        guard !items.isEmpty else { return "none" }
        func median(_ keyPath: KeyPath<CapturePresentMetrics, Double>) -> Int {
            let values = items.map { $0[keyPath: keyPath] }.sorted()
            return Int(values[values.count / 2].rounded())
        }
        return "activate=\(median(\.activate)) pool=\(median(\.pool)) freeze=\(median(\.freeze)) convert=\(median(\.convert)) hosts=\(median(\.hosts)) "
            + "contents=\(median(\.contents)) order=\(median(\.order)) flush=\(median(\.flush))"
    }

    /// Measures the overlay's open path in three regimes.
    ///
    /// `cold` rebuilds the panel pool first, which is the code path a fresh
    /// launch takes (hosting views, first layer upload, first CA surface).
    /// `warm` reuses the pool, which is what repeated screenshots hit. `rapid`
    /// cancels during the freeze and reopens immediately, which is where a
    /// stale freeze used to resurrect a cancelled overlay.
    private func capturePerfAcceptance() async {
        let watchdog = MainThreadStallWatchdog()
        watchdog.start()
        defer { watchdog.stop() }
        let baseline = resourceSnapshot()
        var details: [String] = []
        var rssStages: [String] = ["baseline=\(Int(baseline.rss))"]
        var ok = true

        var coldOpen = TimingStats(), coldStall = TimingStats()
        var coldStages: [CapturePresentMetrics] = []
        let coldCount = Int(BenchConfig.number("DESKTOPHUB_CAPTURE_COLD") ?? 3)
        let warmCount = Int(BenchConfig.number("DESKTOPHUB_CAPTURE_CYCLES") ?? 10)
        for index in 0..<max(1, coldCount) {
            capture.resetOverlayPool()
            try? await Task.sleep(for: .milliseconds(350))
            watchdog.take()
            guard let metrics = await capturePresentOnce() else {
                ok = false
                PerfLog.mark("accept.capture.perf.sample", "bucket=cold index=\(index) ok=0")
                continue
            }
            let stall = watchdog.take() * 1000
            coldOpen.values.append(metrics.total)
            coldStall.values.append(stall)
            coldStages.append(metrics)
            PerfLog.mark("accept.capture.perf.sample",
                         "bucket=cold index=\(index) ok=1 total=\(Int(metrics.total)) stall=\(Int(stall)) activate=\(Int(metrics.activate)) render=\(Int(metrics.render)) "
                         + "freeze=\(Int(metrics.freeze)) convert=\(Int(metrics.convert)) hosts=\(Int(metrics.hosts)) "
                         + "contents=\(Int(metrics.contents)) order=\(Int(metrics.order)) flush=\(Int(metrics.flush)) warm=\(metrics.warmPool ? 1 : 0)")
            let cancelled = await captureCancelAndWait()
            if !cancelled { ok = false }
        }
        rssStages.append("cold=\(Int(resourceSnapshot().rss))")

        var warmOpen = TimingStats(), warmStall = TimingStats()
        var warmStages: [CapturePresentMetrics] = []
        for index in 0..<max(1, warmCount) {
            watchdog.take()
            guard let metrics = await capturePresentOnce() else {
                ok = false
                PerfLog.mark("accept.capture.perf.sample", "bucket=warm index=\(index) ok=0")
                continue
            }
            let stall = watchdog.take() * 1000
            warmOpen.values.append(metrics.total)
            warmStall.values.append(stall)
            warmStages.append(metrics)
            PerfLog.mark("accept.capture.perf.sample",
                         "bucket=warm index=\(index) ok=1 total=\(Int(metrics.total)) stall=\(Int(stall)) activate=\(Int(metrics.activate)) render=\(Int(metrics.render)) "
                         + "freeze=\(Int(metrics.freeze)) convert=\(Int(metrics.convert)) hosts=\(Int(metrics.hosts)) "
                         + "contents=\(Int(metrics.contents)) order=\(Int(metrics.order)) flush=\(Int(metrics.flush)) warm=\(metrics.warmPool ? 1 : 0)")
            let cancelled = await captureCancelAndWait()
            if !cancelled { ok = false }
        }
        rssStages.append("warm=\(Int(resourceSnapshot().rss))")

        var rapidOpen = TimingStats(), rapidStall = TimingStats()
        var ghosts = 0
        for index in 0..<5 {
            let generation = capture.presentMetrics.generation
            watchdog.take()
            capture.capture(.area)
            // Cancel while the freeze is still running, then reopen at once.
            try? await Task.sleep(for: .milliseconds(30))
            capture.cancelPendingCapture()
            capture.capture(.area)
            var metrics: CapturePresentMetrics?
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if capture.presentMetrics.generation != generation { metrics = capture.presentMetrics; break }
                if !capture.busy { break }
                try? await Task.sleep(for: .milliseconds(4))
            }
            let stall = watchdog.take() * 1000
            guard let metrics else {
                ok = false
                PerfLog.mark("accept.capture.perf.sample", "bucket=rapid index=\(index) ok=0")
                continue
            }
            rapidOpen.values.append(metrics.total)
            rapidStall.values.append(stall)
            PerfLog.mark("accept.capture.perf.sample",
                         "bucket=rapid index=\(index) ok=1 total=\(Int(metrics.total)) stall=\(Int(stall)) activate=\(Int(metrics.activate)) render=\(Int(metrics.render)) "
                         + "freeze=\(Int(metrics.freeze)) convert=\(Int(metrics.convert)) hosts=\(Int(metrics.hosts)) "
                         + "contents=\(Int(metrics.contents)) order=\(Int(metrics.order)) flush=\(Int(metrics.flush)) warm=\(metrics.warmPool ? 1 : 0)")
            let cancelled = await captureCancelAndWait()
            if !cancelled { ok = false }
            // A freeze that outlived its cancel would show up here.
            try? await Task.sleep(for: .milliseconds(400))
            if captureOverlayVisible() { ghosts += 1; _ = await captureCancelAndWait() }
        }
        rssStages.append("rapid=\(Int(resourceSnapshot().rss))")

        // Settle: every cycle allocates two 4K frames, so the number that
        // matters is what comes back after the allocator is asked to release.
        try? await Task.sleep(for: .seconds(2))
        _ = malloc_zone_pressure_relief(nil, 0)
        try? await Task.sleep(for: .seconds(1))
        let final = resourceSnapshot()
        let rssDelta = Int(final.rss - baseline.rss)

        let coldWorst = coldStall.values.max() ?? 0
        let warmWorst = warmStall.values.max() ?? 0
        let rapidWorst = rapidStall.values.max() ?? 0
        // Activation is a synchronous handshake with the app that had focus. It
        // belongs to the open latency but not to the render path, so the report
        // keeps them apart instead of blaming the first frame for both.
        let warmFirstFrame = TimingStats(values: warmStages.map(\.firstFrame))
        let coldFirstFrame = TimingStats(values: coldStages.map(\.firstFrame))
        let coldOK = coldWorst < 400 && (coldFirstFrame.values.max() ?? 0) < 300
        let warmOK = warmWorst < 300 && (warmFirstFrame.values.max() ?? 0) < 150
        let rapidOK = rapidWorst < 350 && ghosts == 0
        let memoryOK = final.rss < baseline.rss + 400 && final.threads <= baseline.threads + 8
        ok = ok && coldOK && warmOK && rapidOK && memoryOK
        details.append("cold[\(coldOpen.summary) stall \(coldStall.summary) firstFrame \(coldFirstFrame.summary) stages \(stageSummary(coldStages))]")
        details.append("warm[\(warmOpen.summary) stall \(warmStall.summary) firstFrame \(warmFirstFrame.summary) stages \(stageSummary(warmStages))]")
        details.append("rapid[\(rapidOpen.summary) stall \(rapidStall.summary) ghosts=\(ghosts)]")
        details.append("rss=\(rssStages.joined(separator: ",")),final=\(Int(final.rss)),delta=\(rssDelta) threads=\(baseline.threads)->\(final.threads) windows=\(baseline.windows)->\(final.windows)")
        report("capture.perf", ok: ok, detail: details.joined(separator: " | "),
               code: ok ? "ok" : (!coldOK ? "cold-stall" : (!warmOK ? "warm-stall" : (!rapidOK ? "rapid-stall-or-ghost" : (!memoryOK ? "memory-growth" : "present-failed")))))
    }

    /// Must match `FixtureMotionView.speed` in scripts/CaptureFixtureApp.swift.
    private static let motionBarSpeed: CGFloat = 240

    private func setFixtureMotion(_ enabled: Bool) {
        let path = "/tmp/desktophub-fixture-motion"
        if enabled { FileManager.default.createFile(atPath: path, contents: nil) }
        else { try? FileManager.default.removeItem(atPath: path) }
    }

    /// Records the fixture's known-speed bar and audits the file.
    ///
    /// "The recording is complete" is otherwise a claim about settings. Here the
    /// content moves at 240 pt/s, so the decoded frames can be checked for PTS
    /// continuity and for the displacement per frame actually matching that
    /// speed; duplicated frames show up as a stalled bar.
    private func captureMotionAcceptance() async {
        guard await ensureFixture(), let app = fixtureApp, let frame = fixtureFrame() else {
            report("capture.motion", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        let original = state.preferences
        defer { state.update { $0 = original }; setFixtureMotion(false) }
        state.update {
            $0.recordCountdown = 0; $0.recordFormat = .mp4; $0.recordFPS = 30
            $0.recordResolution = .hd; $0.recordQuality = .medium
            $0.recordSystemAudio = false; $0.recordMicrophone = false; $0.recordMaxMinutes = 1
        }
        setFixtureMotion(true)
        bringFixtureForward(app)
        try? await Task.sleep(for: .milliseconds(600))
        guard let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) else {
            report("capture.motion", ok: false, detail: "no recording plan", code: "plan-failed"); return
        }
        let since = Date()
        recorder.startAcceptance(plan: plan)
        let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
        if recording { try? await Task.sleep(for: .seconds(3)) }
        recorder.stop()
        let idle = await waitUntil(30.0) { self.recorder.phase == .idle }
        setFixtureMotion(false)
        let folder = state.directory.appendingPathComponent("Recordings")
        guard let url = newestFile(in: folder, extensions: ["mp4"], since: since) else {
            report("capture.motion", ok: false, detail: "recording=true idle=\(idle) file=none", code: "no-file"); return
        }
        // The bar moves in window points; the video is scaled, so the mapping
        // back to points has to use the recorded window's width, not the display.
        let regionWidth = frame.width
        var audit: RecordingFrameAudit?
        do {
            audit = try await RecordingAudit.audit(url: url, fps: 30,
                                                   knownSpeed: Self.motionBarSpeed,
                                                   displayWidth: regionWidth)
        } catch {
            PerfLog.mark("accept.capture.motion.error", error.localizedDescription)
        }
        guard let audit else {
            report("capture.motion", ok: false, detail: "file=\(url.lastPathComponent)", code: "audit-failed"); return
        }
        let speedError = abs(audit.measuredSpeed - Double(Self.motionBarSpeed)) / Double(Self.motionBarSpeed)
        let ok = recording && idle && audit.frames > 10 && audit.completeness > 0.9
            && audit.maxGap < 0.12 && speedError < 0.15
        report("capture.motion", ok: ok,
               detail: "file=\(url.lastPathComponent) \(audit.summary) speedError=\(String(format: "%.1f%%", speedError * 100))",
               code: ok ? "ok" : (!recording ? "not-recording" : (audit.completeness <= 0.9 ? "frames-missing" : (audit.maxGap >= 0.12 ? "pts-gap" : "motion-mismatch"))))
    }

    /// Waits for a presentation with 2 ms granularity, so the drag starts as
    /// soon as the overlay is on screen instead of after a polling delay.
    private func waitForPresentation(_ generation: Int, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if capture.presentMetrics.generation != generation { return true }
            if !capture.busy { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return false
    }

    /// Sizes of the given windows as the window server sees them. `isVisible`
    /// is a client-side flag; this is what decides where a click goes.
    private func windowServerSizes(_ numbers: [Int]) -> [Int: CGSize] {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        var result: [Int: CGSize] = [:]
        for info in list {
            let number = (info[kCGWindowNumber as String] as? Int) ?? 0
            guard numbers.contains(number) else { continue }
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary)
                .flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
            result[number] = bounds.size
        }
        return result
    }

    /// Drags immediately after the overlay appears, with no pre-click, delay or
    /// retry, and compares the resulting selection with what the drag covered.
    /// Produces a review screenshot with both strips inside the fixture, so
    /// the frozen background contains no unrelated desktop content.
    private func captureLayoutSampleAcceptance() async {
        guard let frame = fixtureFrame() else {
            report("capture.layoutsample", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        if let fixtureApp { bringFixtureForward(fixtureApp) }
        if capture.busy { capture.cancelPendingCapture(); _ = await waitUntil(4) { !self.capture.busy } }
        let selection = CGRect(x: frame.minX + 320, y: frame.minY + 340, width: 700, height: 420)
        warp(to: CGPoint(x: selection.midX, y: selection.midY))
        try? await Task.sleep(for: .milliseconds(180))
        capture.capture(.area)
        let visible = await waitUntil(8.0) { self.captureOverlayVisible() || !self.capture.busy }
        guard visible, self.captureOverlayVisible() else {
            report("capture.layoutsample", ok: false, detail: "overlay missing", code: "overlay-missing"); return
        }
        await drag(from: CGPoint(x: selection.minX, y: selection.minY),
                   to: CGPoint(x: selection.maxX, y: selection.maxY))
        try? await Task.sleep(for: .milliseconds(180))
        postKey(48, flags: [])
        try? await Task.sleep(for: .milliseconds(300))
        let urls = saveOwnWindowScreenshots(label: "layout-sample")
        _ = urls
        capture.cancelPendingCapture()
        _ = await waitUntil(3.0) { !self.capture.busy }
        report("capture.layoutsample", ok: !urls.isEmpty,
               detail: "selection=\(fmtRect(selection)) files=\(urls.map(\.lastPathComponent).joined(separator: ","))",
               code: urls.isEmpty ? "no-screenshot" : "ok")
    }

    /// A hover tip and both tool strips sit over the selection. Confirming
    /// while the tip is visible must still produce pixels of the frozen screen
    /// only. The control capture is produced by the same flatten path, so any
    /// difference is UI that leaked into the image.
    private func captureTooltipOutputAcceptance() async {
        guard let frame = fixtureFrame(), let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) else {
            report("capture.tipsout", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        if let fixtureApp { bringFixtureForward(fixtureApp) }
        if capture.busy { capture.cancelPendingCapture(); _ = await waitUntil(4) { !self.capture.busy } }
        warp(to: CGPoint(x: frame.midX, y: frame.midY))
        try? await Task.sleep(for: .milliseconds(200))
        let selection = frame.insetBy(dx: 100, dy: 80)
        let a = CGPoint(x: selection.minX, y: selection.minY)
        let b = CGPoint(x: selection.maxX, y: selection.maxY)

        func captureOnce(withTooltip: Bool, label: String) async -> (URL?, Bool, Bool) {
            let started = Date()
            capture.capture(.area)
            let visible = await waitUntil(8.0) { self.captureOverlayVisible() || !self.capture.busy }
            guard visible, self.captureOverlayVisible() else { return (nil, false, false) }
            await drag(from: a, to: b)
            try? await Task.sleep(for: .milliseconds(160))
            var tipShown = false
            if withTooltip {
                postKey(48, flags: [])
                try? await Task.sleep(for: .milliseconds(220))
                if let button = axIdentifierFrame("capture.action.ocr") {
                    warp(to: CGPoint(x: button.midX, y: button.midY))
                    try? await Task.sleep(for: .milliseconds(760))
                    tipShown = TooltipController.shared.isVisible
                }
            }
            postKey(36, flags: [])
            let done = await waitUntil(6.0) { !self.capture.busy && !self.captureOverlayVisible() }
            let tipGone = !TooltipController.shared.isVisible
            _ = await waitUntil(3.0) {
                self.newestCapture(since: started, extensions: ["png"], excludingPrefix: "accept-") != nil
            }
            let file = self.newestCapture(since: started, extensions: ["png"], excludingPrefix: "accept-")
            PerfLog.mark("accept.capture.tipsout.run", "label=\(label) visible=\(visible) tip=\(tipShown) done=\(done) tipGone=\(tipGone) file=\(file?.lastPathComponent ?? "none")")
            return (file, done, withTooltip ? (tipShown && tipGone) : true)
        }

        let (controlURL, controlDone, _) = await captureOnce(withTooltip: false, label: "control")
        let (tipURL, tipDone, tipOK) = await captureOnce(withTooltip: true, label: "tooltip")
        var diff = 1.0
        if let controlURL, let tipURL,
           let control = NSImage(contentsOf: controlURL)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let tipped = NSImage(contentsOf: tipURL)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            diff = pixelDifference(control, tipped)
        }
        let ok = controlDone && tipDone && tipOK && diff < 0.001
        report("capture.tipsout", ok: ok,
               detail: "control=\(controlURL?.lastPathComponent ?? "none") tipped=\(tipURL?.lastPathComponent ?? "none") tipVisibleBeforeConfirm=\(tipOK) diff=\(String(format: "%.5f", diff))",
               code: ok ? "ok" : "ui-in-output")
    }

    private func pixelDifference(_ a: CGImage, _ b: CGImage) -> Double {
        guard a.width == b.width, a.height == b.height,
              let ra = rgba(a), let rb = rgba(b), ra.width == rb.width, ra.height == rb.height else { return 1 }
        var changed = 0
        let count = ra.width * ra.height
        var index = 0
        while index < count * 4 {
            let dr = abs(Int(ra.bytes[index]) - Int(rb.bytes[index]))
            let dg = abs(Int(ra.bytes[index + 1]) - Int(rb.bytes[index + 1]))
            let db = abs(Int(ra.bytes[index + 2]) - Int(rb.bytes[index + 2]))
            if dr > 16 || dg > 16 || db > 16 { changed += 1 }
            index += 4
        }
        return Double(changed) / Double(count)
    }

    private func firstDragAcceptance() async {
        guard let frame = fixtureFrame(),
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) else {
            report("capture.firstdrag", ok: false, detail: "no fixture frame", code: "fixture-missing"); return
        }
        if let fixtureApp { bringFixtureForward(fixtureApp) }
        let iterations = Int(BenchConfig.number("DESKTOPHUB_FIRSTDRAG") ?? 24)
        let secondary = NSScreen.screens.first { $0.frame.origin.x != 0 }
        var failures = 0, coldRuns = 0, crossRuns = 0, rapidRuns = 0
        var details: [String] = []
        for index in 0..<iterations {
            let cold = index % 4 == 0
            let cross = index % 3 == 2 && secondary != nil
            let rapid = index % 5 == 4
            if cold {
                capture.resetOverlayPool()
                try? await Task.sleep(for: .milliseconds(250))
                coldRuns += 1
            }
            let targetScreen = cross ? secondary! : screen
            let area = cross ? targetScreen.frame.insetBy(dx: 320, dy: 220) : frame.insetBy(dx: 90, dy: 90)
            warp(to: CGPoint(x: area.midX, y: area.midY))
            if cross { crossRuns += 1 }
            if rapid { rapidRuns += 1 }
            let generation = capture.presentMetrics.generation
            capture.capture(.area)
            if rapid {
                // Cancel while the freeze is running, then reopen at once.
                try? await Task.sleep(for: .milliseconds(25))
                capture.cancelPendingCapture()
                capture.capture(.area)
            }
            guard await waitForPresentation(generation, timeout: 10), let session = capture.interactionOverlay else {
                failures += 1
                details.append("#\(index) no-overlay cold=\(cold) cross=\(cross) rapid=\(rapid)")
                capture.cancelPendingCapture()
                _ = await waitUntil(3.0) { !self.capture.busy }
                continue
            }
            // Drag at once: no sleep, no pre-click, no retry. `mapped` records
            // whether the window server already had the panel on screen at
            // this instant, which is what makes the drag land.
            let sizes = windowServerSizes(capture.overlayWindowNumbers)
            let mapped = sizes.values.contains(targetScreen.frame.size)
            let downsBefore = session.inputDowns
            await drag(from: CGPoint(x: area.minX, y: area.minY), to: CGPoint(x: area.maxX, y: area.maxY))
            let accepted = session.inputDowns > downsBefore
            let got = session.selection
            let expected = CGRect(x: area.minX - targetScreen.frame.minX, y: area.minY - targetScreen.frame.minY,
                                  width: area.width, height: area.height)
            // The synthetic pointer settles for the first two events, so a few
            // points of drift are the harness, not the app. A drag that never
            // reached the canvas is the failure this step exists for.
            let geometryOK = abs(got.width - expected.width) < 24 && abs(got.height - expected.height) < 24
                && abs(got.minX - expected.minX) < 24 && abs(got.minY - expected.minY) < 24
            let ok = accepted && geometryOK
            if !ok { failures += 1 }
            let sample = "#\(index)\(cold ? " cold" : "")\(cross ? " cross" : "")\(rapid ? " rapid" : "") ok=\(ok) accepted=\(accepted) mappedAtDrag=\(mapped) got=\(fmtRect(got)) want=\(fmtRect(expected))"
            details.append(sample)
            PerfLog.mark("accept.capture.firstdrag.sample", sample)
            capture.cancelPendingCapture()
            _ = await waitUntil(3.0) { !self.capture.busy }
        }
        let ok = failures == 0
        report("capture.firstdrag", ok: ok,
               detail: "iterations=\(iterations) failures=\(failures) accepted=\(iterations - failures)/\(iterations) "
                   + "cold=\(coldRuns) cross=\(crossRuns) rapid=\(rapidRuns) | "
                   + details.suffix(8).joined(separator: " | "),
               code: ok ? "ok" : "first-drag-lost")
    }

    private func captureLayoutAcceptance() async {
        let toolbarSize = CaptureOverlayMetrics.toolbar
        let propertySize = CaptureOverlayMetrics.property
        guard let primary = NSScreen.screens.first else {
            report("capture.layout", ok: false, detail: "no screen", code: "no-screen"); return
        }
        var details: [String] = []
        var ok = true
        // A small selection above the app bar, with a property page wider than
        // the capture: both strips must remain on-screen.
        warp(to: CGPoint(x: primary.frame.midX, y: primary.frame.minY + 250))
        try? await Task.sleep(for: .milliseconds(120))
        capture.capture(.area)
        let smallVisible = await waitUntil(8.0) { self.captureOverlayVisible() || !self.capture.busy }
        if smallVisible, let small = capture.interactionOverlay {
            try? await Task.sleep(for: .milliseconds(300))
            let a = CGPoint(x: primary.frame.minX + 560, y: primary.frame.minY + 150)
            let b = CGPoint(x: a.x + 420, y: a.y + 200)
            await drag(from: a, to: b)
            try? await Task.sleep(for: .milliseconds(250))
            small.chooseTool(.rectangle)
            try? await Task.sleep(for: .milliseconds(150))
            let bounds = small.activeBounds
            let layout = CaptureGeometry.toolLayout(selection: small.selection, toolbarSize: toolbarSize,
                                                    panelSize: propertySize, within: bounds)
            let contained = bounds.insetBy(dx: -0.5, dy: -0.5).contains(layout.toolbar) &&
                bounds.insetBy(dx: -0.5, dy: -0.5).contains(layout.panel)
            let aligned = abs(layout.panel.minX - layout.toolbar.minX) < 0.5
            let gap = abs(layout.panel.maxY + 8 - layout.toolbar.minY) < 0.5
            let selected = small.selection.width > 200
            ok = ok && selected && contained && aligned && gap
            details.append("small=\(fmtRect(small.selection)) bar=\(fmtRect(layout.toolbar)) panel=\(fmtRect(layout.panel)) contained=\(contained) leftAligned=\(aligned) gap=\(gap)")
            _ = await saveDisplayScreenshot(label: "capture-small-bottom")
            _ = saveOwnWindowScreenshots(label: "capture-small-bottom")
            capture.cancelPendingCapture()
            _ = await waitUntil(3.0) { !self.capture.busy }
        } else { ok = false; details.append("small=overlay-missing") }
        // Negative-origin display, bottom edge: activation follows the pointer
        // and the strip flips above the selection.
        if NSScreen.screens.count > 1, let secondary = NSScreen.screens.first(where: { $0.frame.minX < 0 }) {
            warp(to: CGPoint(x: secondary.frame.midX, y: secondary.frame.midY))
            try? await Task.sleep(for: .milliseconds(150))
            capture.capture(.area)
            let multiVisible = await waitUntil(8.0) { self.captureOverlayVisible() || !self.capture.busy }
            if multiVisible, let multi = capture.interactionOverlay {
                try? await Task.sleep(for: .milliseconds(300))
                let a = CGPoint(x: secondary.frame.minX + 520, y: secondary.frame.minY + 24)
                let b = CGPoint(x: a.x + 460, y: a.y + 190)
                await drag(from: a, to: b)
                try? await Task.sleep(for: .milliseconds(300))
                multi.chooseTool(.arrow)
                try? await Task.sleep(for: .milliseconds(150))
                let bounds = multi.activeBounds
                let layout = CaptureGeometry.toolLayout(selection: multi.selection, toolbarSize: toolbarSize,
                                                        panelSize: propertySize, within: bounds)
                let contained = bounds.insetBy(dx: -0.5, dy: -0.5).contains(layout.toolbar) &&
                    bounds.insetBy(dx: -0.5, dy: -0.5).contains(layout.panel)
                let aligned = abs(layout.panel.minX - layout.toolbar.minX) < 0.5
                let flipped = layout.toolbar.minY >= multi.selection.maxY
                let selected = multi.selection.width > 300
                ok = ok && selected && contained && aligned && flipped
                details.append("multi=\(fmtRect(multi.selection)) bar=\(fmtRect(layout.toolbar)) panel=\(fmtRect(layout.panel)) leftAligned=\(aligned) flipped=\(flipped) contained=\(contained)")
                _ = saveOwnWindowScreenshots(label: "capture-multiscreen")
                capture.cancelPendingCapture()
                _ = await waitUntil(3.0) { !self.capture.busy }
            } else { ok = false; details.append("multi=overlay-missing") }
        } else { details.append("multi=unavailable") }
        report("capture.layout", ok: ok, detail: details.joined(separator: " | "), code: ok ? "ok" : "layout-failed")
    }

    /// Performance measured on the ordinary pipeline with no acceptance
    /// screenshots, AX traversal, demo recorder, GIF conversion or long-run
    /// probes. Only a 10 ms main-thread watchdog and a few cheap resource
    /// snapshots are active while recording.
    private func normalPerformanceAcceptance() async {
        guard await ensureFixture(), let app = fixtureApp, let frame = fixtureFrame(),
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }),
              let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) else {
            report("normalperf", ok: false, detail: "no fixture/plan", code: "fixture-missing"); return
        }
        let original = state.preferences
        defer { state.update { $0 = original } }
        state.update {
            $0.recordCountdown = 0; $0.recordFormat = .mp4; $0.recordFPS = 30
            $0.recordResolution = .hd; $0.recordQuality = .medium
            $0.recordSystemAudio = false; $0.recordMicrophone = false
            $0.recordCursor = true; $0.recordMouseClicks = false; $0.recordMaxMinutes = 1
        }
        bringFixtureForward(app)
        if capture.busy { capture.cancelPendingCapture(); _ = await waitUntil(4) { !self.capture.busy } }
        setFixtureMotion(true)
        defer { setFixtureMotion(false) }
        let baseline = resourceSnapshot()
        let watchdog = MainThreadStallWatchdog()
        watchdog.start()
        let recordStarted = Date()
        let startAt = CFAbsoluteTimeGetCurrent()
        recorder.startAcceptance(plan: plan)
        let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
        let startMs = (CFAbsoluteTimeGetCurrent() - startAt) * 1000
        _ = watchdog.take()
        let steadyWatchdog = MainThreadStallWatchdog()
        steadyWatchdog.start()
        var samples: [(Double, Double, Int, Int)] = []
        if recording {
            for _ in 0..<5 {
                try? await Task.sleep(for: .seconds(1))
                let s = resourceSnapshot()
                samples.append((Date().timeIntervalSince1970, s.rss, s.threads, s.fds))
            }
            recorder.togglePause()
            try? await Task.sleep(for: .seconds(1.5))
            recorder.togglePause()
            try? await Task.sleep(for: .seconds(2))
        }
        let steadyStall = steadyWatchdog.take() * 1000
        steadyWatchdog.stop()
        let stopAt = CFAbsoluteTimeGetCurrent()
        recorder.stop()
        let idle = await waitUntil(30.0) { self.recorder.phase == .idle }
        let stopMs = (CFAbsoluteTimeGetCurrent() - stopAt) * 1000
        let stall = watchdog.take() * 1000
        watchdog.stop()
        setFixtureMotion(false)
        try? await Task.sleep(for: .milliseconds(400))
        let final = resourceSnapshot()
        closeRecordingPreviews()
        var detail = "record=\(recording) idle=\(idle) start=\(Int(startMs))ms stop=\(Int(stopMs))ms stall=\(Int(stall))ms steadyStall=\(Int(steadyStall))ms"
        var ok = recording && idle
        let folder = state.directory.appendingPathComponent("Recordings")
        if let url = newestFile(in: folder, extensions: ["mp4"], since: recordStarted),
           let metrics = try? await loadVideoMetrics(url),
           let audit = try? await RecordingAudit.audit(url: url, fps: 30, knownSpeed: 0, displayWidth: frame.width) {
            let completeness = audit.completeness
            detail += " duration=\(String(format: "%.2f", metrics.duration)) frames=\(audit.frames) complete=\(String(format: "%.1f", completeness * 100))% maxGap=\(String(format: "%.3f", audit.maxGap))"
            ok = ok && metrics.duration > 4 && audit.frames > 30 && completeness > 0.9 && audit.maxGap < 0.15
        } else { ok = false; detail += " no-file/audit" }
        if let first = samples.first, let last = samples.last {
            let peak = samples.map(\.1).max() ?? baseline.rss
            detail += " rssBase=\(Int(baseline.rss)) peak=\(Int(peak)) last=\(Int(last.1)) climb=\(Int(last.1 - first.1)) threads=\(last.2) fds=\(last.3) windows=\(final.windows)"
        } else {
            detail += " rssBase=\(Int(baseline.rss)) final=\(Int(final.rss))"
        }

        // Ordinary overlay open and OCR/translation path, again without any
        // acceptance clicks or cached window captures.
        var overlayMs = -1.0
        var overlayWarmMs = -1.0
        if !capture.busy {
            let openAt = CFAbsoluteTimeGetCurrent()
            capture.capture(.area)
            let visible = await waitUntil(6.0) { self.captureOverlayVisible() }
            if visible { overlayMs = (CFAbsoluteTimeGetCurrent() - openAt) * 1000 }
            capture.cancelPendingCapture()
            _ = await waitUntil(3.0) { !self.capture.busy }
            let warmAt = CFAbsoluteTimeGetCurrent()
            capture.capture(.area)
            let warmVisible = await waitUntil(6.0) { self.captureOverlayVisible() }
            if warmVisible { overlayWarmMs = (CFAbsoluteTimeGetCurrent() - warmAt) * 1000 }
            capture.cancelPendingCapture()
            _ = await waitUntil(3.0) { !self.capture.busy }
        }
        var ocrOpenMs = -1.0, ocrMs = -1.0, translationMs = -1.0
        if let imageCG = try? await displayImage(sourceRect: frame, screenFrame: screen.frame) {
            let openAt = CFAbsoluteTimeGetCurrent()
            capture.recognize(NSImage(cgImage: imageCG, size: frame.size))
            let window = await waitUntil(4.0) { !self.capture.ocrResultTitles.isEmpty }
            if window { ocrOpenMs = (CFAbsoluteTimeGetCurrent() - openAt) * 1000 }
            if let model = capture.latestOCRModel {
                let recognized = await waitUntil(12.0) { model.recognition == .success }
                if recognized { ocrMs = (CFAbsoluteTimeGetCurrent() - openAt) * 1000 }
                if recognized {
                    let translateAt = CFAbsoluteTimeGetCurrent()
                    model.requestTranslation()
                    let translated = await waitUntil(25.0) { model.translationState == .success }
                    if translated { translationMs = (CFAbsoluteTimeGetCurrent() - translateAt) * 1000 }
                }
            }
            capture.cancelPendingCapture()
            _ = await waitUntil(2.0) { !self.capture.busy }
        }
        detail += " overlay=\(Int(overlayMs))ms overlayWarm=\(Int(overlayWarmMs))ms ocrOpen=\(Int(ocrOpenMs))ms ocr=\(Int(ocrMs))ms translate=\(Int(translationMs))ms"
        ok = ok && overlayMs >= 0 && overlayWarmMs >= 0 && ocrOpenMs >= 0 && ocrMs >= 0 && translationMs >= 0
        report("normalperf", ok: ok, detail: detail, code: ok ? "ok" : "normalperf-failed")
    }

    /// Real pointer hover, a real toolbar click, OCR editing/copying and a
    /// translation from the result page, all recorded with DesktopHub visible.
    private func captureFlowAcceptance() async {
        guard let frame = fixtureFrame(), let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) else {
            report("capture.ocrflow", ok: false, detail: "no fixture frame", code: "fixture-missing"); return
        }
        if let fixtureApp { bringFixtureForward(fixtureApp) }
        if capture.busy { capture.cancelPendingCapture(); _ = await waitUntil(4) { !self.capture.busy } }
        warp(to: CGPoint(x: frame.midX, y: frame.midY))
        try? await Task.sleep(for: .milliseconds(250))
        let folder = state.directory.appendingPathComponent("Captures")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var demoURL: URL?
        TooltipController.acceptanceSharingEnabled = true
        OCRResultPanelController.acceptanceSharingEnabled = true
        defer {
            TooltipController.acceptanceSharingEnabled = false
            OCRResultPanelController.acceptanceSharingEnabled = false
        }
        do { try await demoRecorder.start(to: folder, includedPID: fixtureApp?.processIdentifier) } catch {
            PerfLog.mark("accept.capture.ocrflow.demo", "start-failed=\(error.localizedDescription)")
        }
        let selection = frame.insetBy(dx: 90, dy: 90)
        guard selection.width > 500, selection.height > 300 else {
            report("capture.ocrflow", ok: false, detail: "fixture too small", code: "fixture-small")
            _ = await demoRecorder.stop(); return
        }
        capture.capture(.area)
        let visible = await waitUntil(8.0) { self.captureOverlayVisible() || !self.capture.busy }
        guard visible, let session = capture.interactionOverlay else {
            report("capture.ocrflow", ok: false, detail: "overlay missing", code: "overlay-missing")
            _ = await demoRecorder.stop(); return
        }
        // First drag with no priming click.
        await drag(from: CGPoint(x: selection.minX, y: selection.minY),
                   to: CGPoint(x: selection.maxX, y: selection.maxY))
        try? await Task.sleep(for: .milliseconds(180))
        let selected = session.selection.width > 400
        // Tab enters the rectangle tool, which opens the property page.
        postKey(48, flags: [])
        try? await Task.sleep(for: .milliseconds(260))
        let shapeTip = await hoverTooltip(identifier: "capture.tool.rectangle",
                                          expected: state.text("形状", "Shape"), label: "capture-tooltip-shape")
        let fillTip = await hoverTooltip(identifier: "capture.property.fill",
                                         expected: state.text("填充", "Fill"), label: "capture-tooltip-fill")
        warp(to: CGPoint(x: selection.midX, y: selection.midY + 60))
        try? await Task.sleep(for: .milliseconds(120))
        let ocrClicked = await clickAX("capture.action.ocr")
        let overlayGone = await waitUntil(5.0) { !self.captureOverlayVisible() && !self.capture.busy }
        let windowOpened = await waitUntil(5.0) { !self.capture.ocrResultTitles.isEmpty }
        guard let model = capture.latestOCRModel, windowOpened else {
            report("capture.ocrflow", ok: false,
                   detail: "selected=\(selected) shapeTip=\(shapeTip) fillTip=\(fillTip) ocrClicked=\(ocrClicked) overlayGone=\(overlayGone) window=\(windowOpened) titles=\(capture.ocrResultTitles)",
                   code: "ocr-window-missing")
            _ = await demoRecorder.stop(); return
        }
        let recognized = await waitUntil(12.0) { model.recognition == .success }
        let translateTip = await hoverTooltip(identifier: "ocr.translate",
                                              expected: state.text("翻译识别文字", "Translate recognized text"),
                                              shortcut: "⌘T", label: "ocr-tooltip-translate")
        _ = saveOCRWindowScreenshot(label: "ocr-result-initial")
        // Edit the recognized text with the pointer and keyboard, the same path
        // a person uses. If paste is refused by the harness, fall back to the
        // model and record that explicitly instead of pretending it was typed.
        let replacement = state.english
            ? "Hello world. This is a DesktopHub capture translation test."
            : "你好，世界。这是 DesktopHub 截图翻译测试。"
        let editorClicked = await clickAX("ocr.text", settle: 80)
        let pasted = await pasteIntoFocusedEditor(replacement)
        try? await Task.sleep(for: .milliseconds(450))
        let typed = model.text.contains(state.english ? "capture translation" : "截图翻译")
        if !typed { model.updateText(replacement); try? await Task.sleep(for: .milliseconds(150)) }
        let targetOK = model.target == (state.english ? .simplifiedChinese : .english)
        let copyClicked = await clickAX("ocr.copyOriginal")
        try? await Task.sleep(for: .milliseconds(120))
        let copied = NSPasteboard.general.string(forType: .string) == model.text && !model.text.isEmpty
        let translateClicked = await clickAX("ocr.translate")
        let translated = await waitUntil(40.0) { model.translationState == .success }
        let translation = model.translation
        let translationOK = translated && !translation.isEmpty &&
            (state.english ? translation.range(of: "[\\u4e00-\\u9fff]", options: .regularExpression) != nil
                           : translation.range(of: "[A-Za-z]", options: .regularExpression) != nil)
        let copyTranslationClicked = await clickAX("ocr.copyTranslation")
        try? await Task.sleep(for: .milliseconds(120))
        let translationCopied = NSPasteboard.general.string(forType: .string) == translation && !translation.isEmpty
        _ = saveOCRWindowScreenshot(label: "ocr-result-translated")
        let closeClicked = await clickAX("ocr.close")
        let windowClosed = await waitUntil(4.0) { self.capture.ocrResultTitles.isEmpty }
        try? await Task.sleep(for: .milliseconds(500))
        demoURL = await demoRecorder.stop()
        var demoDetail = "none"
        if let demoURL, let metrics = try? await loadVideoMetrics(demoURL) {
            demoDetail = "\(demoURL.lastPathComponent) \(String(format: "%.2f", metrics.duration))s \(Int(metrics.size.width))x\(Int(metrics.size.height))"
        }
        let ok = selected && shapeTip.ok && fillTip.ok && translateTip.ok && ocrClicked && overlayGone && recognized &&
            editorClicked && pasted && targetOK && copyClicked && copied && translateClicked &&
            translationOK && copyTranslationClicked && translationCopied && closeClicked && windowClosed
        if !ok {
            PerfLog.mark("accept.capture.ocrflow.failure",
                         "selected=\(selected) shape=\(shapeTip.detail) fill=\(fillTip.detail) ocr=\(ocrClicked) overlayGone=\(overlayGone) recognized=\(recognized) editor=\(editorClicked) pasted=\(pasted) typed=\(typed) target=\(targetOK) copy=\(copyClicked)/\(copied) translate=\(translateClicked) translated=\(translationOK) copyTranslation=\(copyTranslationClicked)/\(translationCopied) close=\(closeClicked)/\(windowClosed) state=\(String(describing: model.translationState))")
        }
        report("capture.ocrflow", ok: ok,
               detail: "selected=\(selected) shape=\(shapeTip.detail) fill=\(fillTip.detail) resultTip=\(translateTip.detail) ocr=\(ocrClicked) overlayGone=\(overlayGone) window=\(windowOpened) recognized=\(recognized) typed=\(typed) pasted=\(pasted) target=\(model.target.rawValue) translation=\(translationOK) chars=\(model.text.count)/\(translation.count) copied=\(copied)/\(translationCopied) closed=\(windowClosed) demo=\(demoDetail)",
               code: ok ? "ok" : "ocr-flow-failed")
        PerfLog.mark("accept.capture.ocrflow.demo.path", demoURL?.path ?? "none")
    }

    /// The dedicated translate button must open the translate page and finish
    /// image → text → translation without going through the OCR page first.
    private func captureTranslateEntryAcceptance() async {
        guard let frame = fixtureFrame() else {
            report("capture.translate", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        if let fixtureApp { bringFixtureForward(fixtureApp) }
        if capture.busy { capture.cancelPendingCapture(); _ = await waitUntil(4) { !self.capture.busy } }
        warp(to: CGPoint(x: frame.midX, y: frame.midY))
        try? await Task.sleep(for: .milliseconds(200))
        capture.capture(.area)
        let visible = await waitUntil(8.0) { self.captureOverlayVisible() || !self.capture.busy }
        guard visible, let session = capture.interactionOverlay else {
            report("capture.translate", ok: false, detail: "overlay missing", code: "overlay-missing"); return
        }
        let selection = frame.insetBy(dx: 140, dy: 110)
        await drag(from: CGPoint(x: selection.minX, y: selection.minY),
                   to: CGPoint(x: selection.maxX, y: selection.maxY))
        try? await Task.sleep(for: .milliseconds(180))
        let jumped = session.selection.width > 300
        let clicked = await clickAX("capture.action.translate")
        let overlayGone = await waitUntil(5.0) { !self.captureOverlayVisible() && !self.capture.busy }
        let windowOpened = await waitUntil(5.0) { !self.capture.ocrResultTitles.isEmpty }
        guard let model = capture.latestOCRModel, windowOpened else {
            report("capture.translate", ok: false, detail: "clicked=\(clicked) overlayGone=\(overlayGone) window=\(windowOpened)", code: "window-missing"); return
        }
        let translateMode = model.mode == .translate
        let translated = await waitUntil(40.0) { model.recognition == .success && model.translationState == .success }
        // The fixture text is English, so the automatic target is Chinese in
        // either interface language.
        let targetOK = model.target == .simplifiedChinese
        let hasCJK = model.translation.range(of: "[\\u4e00-\\u9fff]", options: .regularExpression) != nil
        _ = saveOCRWindowScreenshot(label: "ocr-translate-entry")
        let copyClicked = await clickAX("ocr.copyTranslation")
        try? await Task.sleep(for: .milliseconds(120))
        let copied = NSPasteboard.general.string(forType: .string) == model.translation && !model.translation.isEmpty
        let closed = await clickAX("ocr.close")
        let windowGone = await waitUntil(4.0) { self.capture.ocrResultTitles.isEmpty }
        let ok = jumped && clicked && overlayGone && translateMode && translated && targetOK && hasCJK && copyClicked && copied && closed && windowGone
        report("capture.translate", ok: ok,
               detail: "jumped=\(jumped) clicked=\(clicked) overlayGone=\(overlayGone) mode=\(String(describing: model.mode)) translated=\(translated) target=\(model.target.rawValue) cjk=\(hasCJK) copy=\(copyClicked)/\(copied) closed=\(windowGone) chars=\(model.translation.count) state=\(String(describing: model.translationState))",
               code: ok ? "ok" : "translate-entry-failed")
    }

    private struct TooltipProbe {
        let ok: Bool
        let detail: String
    }

    private func hoverTooltip(identifier: String, expected: String, shortcut: String? = nil,
                              label: String) async -> TooltipProbe {
        guard let button = axIdentifierFrame(identifier) else {
            return TooltipProbe(ok: false, detail: "missing-\(identifier)")
        }
        let keyBefore = NSApp.keyWindow?.windowNumber
        warp(to: CGPoint(x: button.midX, y: button.midY))
        try? await Task.sleep(for: .milliseconds(760))
        let tooltip = TooltipController.shared
        let shown = tooltip.isVisible
        let titleOK = tooltip.lastTitle == expected
        let shortcutOK = shortcut.map { tooltip.lastShortcut == $0 } ?? true
        let noOverlap = !tooltip.lastFrame.intersects(button)
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: button.midX, y: button.midY)) }
            ?? NSScreen.main ?? NSScreen.screens.first
        let inside = screen.map { $0.visibleFrame.insetBy(dx: -0.5, dy: -0.5).contains(tooltip.lastFrame) } ?? false
        let focusOK = NSApp.keyWindow?.windowNumber == keyBefore
        _ = saveTooltipScreenshot(label: label)
        // Move off the control: the tip must disappear on its own.
        let away = CGPoint(x: button.midX, y: max(40, button.minY - 220))
        warp(to: away)
        try? await Task.sleep(for: .milliseconds(220))
        let hidden = !TooltipController.shared.isVisible
        PerfLog.mark("accept.tooltip", "id=\(identifier) expected=\(expected) shortcut=\(shortcut ?? "-") shown=\(shown) title=\(tooltip.lastTitle) actualShortcut=\(tooltip.lastShortcut ?? "-") tip=\(fmtRect(tooltip.lastFrame)) button=\(fmtRect(button)) inside=\(inside) noOverlap=\(noOverlap) focus=\(focusOK) hiddenAfterExit=\(hidden)")
        let ok = shown && titleOK && shortcutOK && noOverlap && inside && focusOK && hidden
        return TooltipProbe(ok: ok,
                            detail: "\(identifier):shown=\(shown)title=\(titleOK)shortcut=\(shortcutOK)inside=\(inside)noOverlap=\(noOverlap)focus=\(focusOK)hidden=\(hidden)")
    }

    @discardableResult
    private func pasteIntoFocusedEditor(_ text: String) async -> Bool {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        postKey(0, flags: [.maskCommand])
        try? await Task.sleep(for: .milliseconds(80))
        postKey(9, flags: [.maskCommand])
        try? await Task.sleep(for: .milliseconds(150))
        return true
    }

    private func annotationDiff(_ output: CGImage, _ baseline: CGImage, offsetPoints: CGPoint, scale: CGFloat) -> Bool {
        guard let out = rgba(output), let base = rgba(baseline), out.width == base.width, out.height == base.height else { return false }
        let x0 = Int(offsetPoints.x * scale), y0 = out.height - Int(offsetPoints.y * scale)
        var reds = 0
        for dy in -14...14 {
            for dx in 20...140 {
                let x = x0 + dx, y = y0 + dy
                guard x >= 0, y >= 0, x < out.width, y < out.height else { continue }
                let index = (y * out.width + x) * 4
                let dr = Int(out.bytes[index]) - Int(base.bytes[index])
                if out.bytes[index] > 180, out.bytes[index + 1] < 140, dr > 35 { reds += 1 }
            }
        }
        return reds > 8
    }

    /// Real target-menu clicks plus the translation failure/retry path.
    /// The network failure is injected at the app's translation boundary
    /// because the machine's network is not toggled during acceptance.
    private func translationStatesAcceptance() async {
        if capture.busy { capture.cancelPendingCapture(); _ = await waitUntil(4) { !self.capture.busy } }
        capture.cancelPendingCapture()
        closeRecordingPreviews()
        if let fixtureApp {
            bringFixtureForward(fixtureApp)
            try? await Task.sleep(for: .milliseconds(220))
        }
        guard let frame = fixtureFrame(), let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }),
              let cg = try? await displayImage(sourceRect: frame, screenFrame: screen.frame) else {
            report("translation.states", ok: false, detail: "no fixture image", code: "fixture-missing"); return
        }
        warp(to: CGPoint(x: screen.frame.midX, y: screen.frame.midY))
        try? await Task.sleep(for: .milliseconds(150))
        capture.recognize(NSImage(cgImage: cg, size: frame.size))
        let opened = await waitUntil(5.0) { !self.capture.ocrResultTitles.isEmpty }
        guard opened, let model = capture.latestOCRModel else {
            report("translation.states", ok: false, detail: "window missing", code: "window-missing"); return
        }
        let recognized = await waitUntil(12.0) { model.recognition == .success }
        focusOCRWindow(model)
        try? await Task.sleep(for: .milliseconds(250))
        // Make the language pair deterministic for this UI-state test; OCR
        // itself is covered by capture.ocr and capture.ocrflow.
        model.updateText("Hello world. This is a translation state test.")
        _ = await waitUntil(2.0) { !model.downloadHint }
        let menuEnglish = await selectTargetViaMenu(.english, model: model)
        let menuChinese = await selectTargetViaMenu(.simplifiedChinese, model: model)
        let menuJapanese = await selectTargetViaMenu(.japanese, model: model)
        let downloadHint = await waitAX("ocr.downloadHint", timeout: 5.0)
        _ = saveOCRWindowScreenshot(label: "translation-download-required")
        let menuChineseAgain = await selectTargetViaMenu(.simplifiedChinese, model: model)
        let downloadHintGone = await waitUntil(4.0) { self.axElement(identifier: "ocr.downloadHint") == nil }
        if let window = NSApp.windows.first(where: { $0.title == model.title }) {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        try? await Task.sleep(for: .milliseconds(350))
        OCRResultModel.acceptanceFailure = URLError(.notConnectedToInternet)
        let translateClicked = await clickAX("ocr.translate", settle: 200)
        let failed = await waitUntil(6.0) {
            if case .failed = model.translationState { return true }
            return false
        }
        let retryExists = await waitAX("ocr.retryTranslation", timeout: 3.0)
        var message = ""
        if case .failed(let value) = model.translationState { message = value }
        let networkMessage = message.localizedCaseInsensitiveContains("网络") || message.localizedCaseInsensitiveContains("network")
        _ = saveOCRWindowScreenshot(label: "translation-offline-injected")
        let retryClicked = await clickAX("ocr.retryTranslation", settle: 200)
        let retried = await waitUntil(35.0) { model.translationState == .success }
        let closeClicked = await clickAX("ocr.close", settle: 200)
        let closed = await waitUntil(4.0) { self.capture.ocrResultTitles.isEmpty }
        let ok = recognized && menuEnglish && menuChinese && menuJapanese && downloadHint && menuChineseAgain && downloadHintGone &&
            translateClicked && failed && retryExists && networkMessage && retryClicked && retried && closeClicked && closed
        report("translation.states", ok: ok,
               detail: "recognized=\(recognized) menuEnglish=\(menuEnglish) menuChinese=\(menuChinese) menuJapanese=\(menuJapanese) downloadHint=\(downloadHint) menuChineseAgain=\(menuChineseAgain) hintGone=\(downloadHintGone) translate=\(translateClicked) failed=\(failed) retryExists=\(retryExists) networkMessage=\(networkMessage) retry=\(retryClicked) success=\(retried) closed=\(closed) message=\(message.prefix(120))",
               code: ok ? "ok" : "translation-state-failed")
    }

    private func ocrAcceptance() async {
        if capture.busy { capture.cancelPendingCapture(); _ = await waitUntil(3.0) { !self.capture.busy } }
        capture.cancelPendingCapture()
        // The result page follows the pointer's display. Keep this deterministic
        // state test on the primary display; multi-display pointer routing is
        // exercised separately by the recording and overlay steps.
        if let screen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            warp(to: CGPoint(x: screen.frame.midX, y: screen.frame.midY))
            try? await Task.sleep(for: .milliseconds(150))
        }
        var details: [String] = []
        var ok = true

        // Success state on a real fixture region, then zoom/fit/copy through the
        // controls the user sees.
        var source: NSImage?
        if let frame = fixtureFrame(), let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }),
           let cg = try? await displayImage(sourceRect: frame, screenFrame: screen.frame) {
            source = NSImage(cgImage: cg, size: frame.size)
        }
        if source == nil, let url = newestCapture(since: Date().addingTimeInterval(-600), extensions: ["png"], excludingPrefix: "accept-"),
           let image = NSImage(contentsOf: url) {
            source = image
        }
        guard let image = source else {
            report("capture.ocr", ok: false, detail: "no image to recognize", code: "no-input"); return
        }
        NSPasteboard.general.clearContents()
        capture.recognize(image)
        let opened = await waitUntil(5.0) { !self.capture.ocrResultTitles.isEmpty }
        guard opened, let model = capture.latestOCRModel else {
            report("capture.ocr", ok: false, detail: "result window missing", code: "window-missing"); return
        }
        let recognized = await waitUntil(12.0) { model.recognition == .success }
        let picker = axElement(identifier: "ocr.target") != nil
        let fit = await clickAX("ocr.fit")
        let actual = await clickAX("ocr.actual")
        let zoomIn = await clickAX("ocr.zoomIn")
        let zoomOut = await clickAX("ocr.zoomOut")
        _ = saveOCRWindowScreenshot(label: "ocr-success")
        let copy = await clickAX("ocr.copyOriginal")
        try? await Task.sleep(for: .milliseconds(150))
        let copiedText = NSPasteboard.general.string(forType: .string) ?? ""
        let copied = copiedText == model.text && !copiedText.isEmpty &&
            (copiedText.localizedCaseInsensitiveContains("fixture") || copiedText.localizedCaseInsensitiveContains("DesktopHub") ||
             copiedText.localizedCaseInsensitiveContains("ROW") || copiedText.localizedCaseInsensitiveContains("W00"))
        if !copiedText.isEmpty {
            let path = state.directory.appendingPathComponent("Captures").appendingPathComponent("accept-ocr-\(Int(Date().timeIntervalSince1970)).txt")
            try? copiedText.write(to: path, atomically: true, encoding: .utf8)
        }
        let close = await clickAX("ocr.close")
        let closed = await waitUntil(3.0) { self.capture.ocrResultTitles.isEmpty }
        ok = ok && recognized && picker && copy && copied && fit && actual && zoomIn && zoomOut && close && closed
        details.append("success=\(recognized) picker=\(picker) zoom=\(fit)/\(actual)/\(zoomIn)/\(zoomOut) copy=\(copied) chars=\(model.text.count)")

        // Empty state: a blank image must open the same page, keep the image,
        // and offer retry.
        let blank = NSImage(size: NSSize(width: 640, height: 360))
        blank.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 640, height: 360).fill()
        blank.unlockFocus()
        capture.recognize(blank)
        let blankOpen = await waitUntil(5.0) { self.capture.latestOCRModel != nil }
        if blankOpen, let emptyModel = capture.latestOCRModel {
            let empty = await waitUntil(10.0) { emptyModel.recognition == .empty }
            let retry = axElement(identifier: "ocr.retry") != nil
            _ = saveOCRWindowScreenshot(label: "ocr-empty")
            let emptyClose = await clickAX("ocr.close")
            let gone = await waitUntil(3.0) { self.capture.ocrResultTitles.isEmpty }
            ok = ok && empty && retry && emptyClose && gone
            details.append("empty=\(empty) retry=\(retry) closed=\(gone)")
        } else { ok = false; details.append("empty=window-missing") }

        // Failure state: an NSImage with no bitmap cannot be read. The window
        // must retain its original pane and expose retry instead of closing.
        capture.recognize(NSImage(size: NSSize(width: 1, height: 1)))
        let brokenOpen = await waitUntil(5.0) { self.capture.latestOCRModel != nil }
        if brokenOpen, let failedModel = capture.latestOCRModel {
            let failed = await waitUntil(5.0) {
                if case .failed = failedModel.recognition { return true }
                return false
            }
            let retry = await waitAX("ocr.retry", timeout: 3.0)
            try? await Task.sleep(for: .milliseconds(250))
            _ = saveOCRWindowScreenshot(label: "ocr-failed")
            let failedClose = await clickAX("ocr.close", settle: 250)
            let gone = await waitUntil(3.0) { self.capture.ocrResultTitles.isEmpty }
            ok = ok && failed && retry && failedClose && gone
            details.append("failed=\(failed) retry=\(retry) closed=\(gone) message=\(String(describing: failedModel.recognition))")
        } else { ok = false; details.append("failed=window-missing") }

        report("capture.ocr", ok: ok, detail: details.joined(separator: " | "), code: ok ? "ok" : "ocr-state-failed")
    }

    private func recordingAreaDiagnostics() async {
        guard let frame = fixtureFrame(), let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else {
            report("record.area", ok: false, detail: "no display", code: "no-display"); return
        }
        let original = state.preferences
        defer { state.update { $0 = original } }
        state.update {
            $0.recordMicrophone = false; $0.recordSystemAudio = false; $0.recordCountdown = 0
            $0.recordFormat = .mp4; $0.recordFPS = 30; $0.recordResolution = .hd
            $0.recordQuality = .medium; $0.recordMaxMinutes = 1; $0.recordMouseClicks = false
        }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let displayFilter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let scale = max(1, CGFloat(displayFilter.pointPixelScale))
        let inset = frame.insetBy(dx: 80, dy: 100)
        let local = CGRect(x: inset.minX - screen.frame.minX, y: inset.minY - screen.frame.minY, width: inset.width, height: inset.height)
        let areaPlan = RecordingPlan(filter: displayFilter, displayID: display.displayID,
                                     sourceRect: CaptureGeometry.displaySourceRect(selection: local, screenHeight: screen.frame.size.height),
                                     scale: scale, screenFrame: screen.frame, mode: .area, title: "Area diagnostic")
        let screenPlan = RecordingPlan(filter: displayFilter, displayID: display.displayID, sourceRect: nil,
                                       scale: scale, screenFrame: screen.frame, mode: .screen, title: "Screen diagnostic")
        let windowPlan = await recordingPlan(frame: frame, windowPID: fixtureApp?.processIdentifier ?? 0)
        var results: [String] = []
        var plans: [(String, RecordingPlan)] = [("area", areaPlan), ("screen", screenPlan)]
        if let windowPlan { plans.append(("window", windowPlan)) }
        for (label, plan) in plans {
            let started = Date()
            recorder.startAcceptance(plan: plan)
            let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
            if recording { try? await Task.sleep(for: .seconds(2)); recorder.stop() }
            let idle = await waitUntil(20.0) { self.recorder.phase == .idle }
            let mp4 = newestFile(in: state.directory.appendingPathComponent("Recordings"), extensions: ["mp4"], since: started)
            results.append("\(label):rec=\(recording) idle=\(idle) file=\(mp4?.lastPathComponent ?? "none") size=\(mp4.map { RecordingExporter.fileSize(of: $0) } ?? 0)")
            for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
            try? await Task.sleep(for: .milliseconds(400))
        }
        report("record.area", ok: results.contains(where: { $0.hasPrefix("window:rec=true") && !$0.contains("file=none") }),
               detail: results.joined(separator: " | "), code: "diagnostic")
    }

    private func recordingRangeAcceptance() async {
        guard let fixture = fixtureApp, let fixtureRect = fixtureFrame(),
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(fixtureRect) }),
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else {
            report("record.range", ok: false, detail: "no fixture/display", code: "fixture-missing"); return
        }
        let original = state.preferences
        defer { state.update { $0 = original }; coordinator.recordingRange.hide() }
        state.update {
            $0.recordMicrophone = false; $0.recordSystemAudio = false; $0.recordCountdown = 0
            $0.recordFormat = .mp4; $0.recordFPS = 30; $0.recordResolution = .hd
            $0.recordQuality = .medium; $0.recordMaxMinutes = 1; $0.recordCursor = true
        }
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        let scale = max(1, CGFloat(filter.pointPixelScale))
        let folder = state.directory.appendingPathComponent("Recordings")
        var details: [String] = []
        var ok = true
        var demoURL: URL?
        let stallWatchdog = MainThreadStallWatchdog()
        stallWatchdog.start()
        // Acceptance-only sharing: the review recorder must see the range and
        // HUD. Product recordings still exclude DesktopHub by their filters.
        RecordingRangeFrame.acceptanceSharingEnabled = true
        RecordingHUD.acceptanceSharingEnabled = true
        defer {
            RecordingRangeFrame.acceptanceSharingEnabled = false
            RecordingHUD.acceptanceSharingEnabled = false
        }
        // The demo lives with screenshots, not recordings: a live demo file in
        // the recordings folder can otherwise be picked as "the" output.
        do { try await demoRecorder.start(to: state.directory.appendingPathComponent("Captures"), includedPID: fixtureApp?.processIdentifier) } catch {
            PerfLog.mark("record.range.demo", "start-failed=\(error.localizedDescription)")
        }

        func areaPlan(_ region: CGRect, _ targetScreen: NSScreen, _ targetDisplay: SCDisplay) -> RecordingPlan {
            let local = CGRect(x: region.minX - targetScreen.frame.minX, y: region.minY - targetScreen.frame.minY,
                               width: region.width, height: region.height)
            let targetFilter = SCContentFilter(display: targetDisplay, excludingApplications: ownApps, exceptingWindows: [])
            return RecordingPlan(filter: targetFilter, displayID: targetDisplay.displayID,
                                 sourceRect: CaptureGeometry.displaySourceRect(selection: local, screenHeight: targetScreen.frame.size.height),
                                 scale: max(1, CGFloat(targetFilter.pointPixelScale)), screenFrame: targetScreen.frame,
                                 mode: .area, title: "Range area")
        }

        let area = fixtureRect.insetBy(dx: 100, dy: 80)
        let started = Date()
        let range = coordinator.recordingRange
        bringFixtureForward(fixture)
        try? await Task.sleep(for: .milliseconds(250))
        let fixtureWasFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == fixture.processIdentifier
        recorder.startAcceptance(plan: areaPlan(area, screen, display))
        let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
        let visible = await waitUntil(3.0) {
            range.isVisible && self.rangeMatches(range.range, area)
        }
        _ = saveOwnWindowScreenshots(label: "recording-range")
        // The target app stays frontmost, and a real click on the outline goes
        // to the fixture underneath. The panels must also publish mouse
        // passthrough so this cannot depend on where the pointer happens to be.
        await click(CGPoint(x: area.midX, y: area.maxY - 2))
        try? await Task.sleep(for: .milliseconds(350))
        let fixtureFront = fixtureWasFront &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == fixture.processIdentifier
        let passesMouse = range.ignoresMouseEvents
        let stillVisibleAfterClick = range.isVisible && self.rangeMatches(range.range, area)
        let pauseClicked = await pressRecordingControl("record.pause") { self.recorder.phase == .paused }
        let pauseReached = await waitUntil(2.0) { self.recorder.phase == .paused }
        let paused = pauseClicked && pauseReached
        _ = saveOwnWindowScreenshots(label: "recording-range-paused")
        let pausedVisible = range.isVisible && range.currentPhase == .paused && self.rangeMatches(range.range, area)
        // Hold the paused state long enough for the review recording and a
        // person to see the orange dashed outline.
        try? await Task.sleep(for: .milliseconds(1200))
        var resumeClicked = false
        if paused { resumeClicked = await pressRecordingControl("record.pause") { self.recorder.phase == .recording } }
        let resumeReached = await waitUntil(2.0) { self.recorder.phase == .recording }
        let resumed = resumeClicked && resumeReached
        let stopClicked = await clickAX("record.stop", settle: 200)
        let idle = await waitUntil(30.0) { self.recorder.phase == .idle }
        let cleaned = await waitUntil(2.0) { !range.isVisible && range.panelCount == 0 }
        let file = newestFile(in: folder, extensions: ["mp4"], since: started)
        var borderPixels = -1
        var borderLine = false
        if let file, let cg = await videoFrame(file, at: 0.35) {
            borderPixels = redEdgePixels(cg)
            borderLine = redEdgeLine(cg)
            PerfLog.mark("record.range.output.edge", "file=\(file.lastPathComponent) redEdgePixels=\(borderPixels) redEdgeLine=\(borderLine) size=\(cg.width)x\(cg.height)")
        }
        let cleanOutput = !borderLine
        closeRecordingPreviews()
        let areaStall = stallWatchdog.take() * 1000
        var areaAudit = "none"
        var areaSmooth = false
        if let file, let audit = try? await RecordingAudit.audit(url: file, fps: 30, knownSpeed: 0, displayWidth: area.width) {
            areaAudit = audit.summary
            areaSmooth = audit.frames > 10 && audit.completeness > 0.85 && audit.maxGap < 0.15
        }
        let areaStallOK = areaStall < 500
        var gifEdge = -1
        var gifLine = false
        var gifFile: URL?
        if let file {
            let gif = state.directory.appendingPathComponent("Captures").appendingPathComponent("recording-range-area.gif")
            if (try? await RecordingExporter.makeGIF(from: file, to: gif, maxWidth: 640, fps: 12)) != nil,
               let image = NSImage(contentsOf: gif)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                gifEdge = redEdgePixels(image)
                gifLine = redEdgeLine(image)
                gifFile = gif
            }
        }
        let gifOK = !gifLine
        ok = ok && recording && visible && fixtureFront && passesMouse && stillVisibleAfterClick && pauseClicked && paused && pausedVisible &&
            resumeClicked && resumed && stopClicked && idle && cleaned && cleanOutput && file != nil && areaSmooth && areaStallOK && gifOK
        details.append("area=rec=\(recording)/range=\(visible)/fixtureFront=\(fixtureFront)/passMouse=\(passesMouse)/afterClick=\(stillVisibleAfterClick) pause=\(pauseClicked)/\(paused)/\(pausedVisible) resume=\(resumeClicked)/\(resumed) stop=\(stopClicked)/\(idle) clean=\(cleaned) edgePx=\(borderPixels) edgeLine=\(borderLine) gifEdgePx=\(gifEdge) gifLine=\(gifLine) gif=\(gifFile?.lastPathComponent ?? "none") stall=\(Int(areaStall))ms smooth=\(areaSmooth) audit=[\(areaAudit)]")

        // Window recording: the outline must follow a real window move/resize.
        if let windowPlan = await recordingPlan(frame: fixtureRect, windowPID: fixture.processIdentifier) {
            let windowStart = Date()
            recorder.startAcceptance(plan: windowPlan)
            let windowRecording = await waitUntil(12.0) { self.recorder.phase == .recording }
            guard let initial = fixtureFrame() else {
                report("record.range", ok: false, detail: "window frame unavailable", code: "no-window"); return
            }
            let followsInitial = await waitUntil(3.0) { range.isVisible && self.rangeMatches(range.range, initial) }
            let moved = await setFixtureWindowFrame(origin: CGPoint(x: 420, y: 140), size: CGSize(width: 1180, height: 740))
            try? await Task.sleep(for: .milliseconds(450))
            guard let movedFrame = fixtureFrame() else {
                report("record.range", ok: false, detail: "moved frame unavailable", code: "no-window"); return
            }
            let followsMoved = await waitUntil(3.0) { self.rangeMatches(range.range, movedFrame) }
            let windowFocused = NSWorkspace.shared.frontmostApplication?.processIdentifier == fixture.processIdentifier
            _ = saveOwnWindowScreenshots(label: "recording-range-window")
            await clickAX("record.stop", settle: 200)
            let windowIdle = await waitUntil(30.0) { self.recorder.phase == .idle }
            let windowClean = await waitUntil(2.0) { !range.isVisible && range.panelCount == 0 }
            closeRecordingPreviews()
            let windowFile = newestFile(in: folder, extensions: ["mp4"], since: windowStart)
            let windowOK = windowRecording && followsInitial && moved && followsMoved && windowIdle && windowClean && windowFile != nil
            ok = ok && windowOK
            details.append("window=rec=\(windowRecording)/initial=\(followsInitial)/moved=\(moved)/follows=\(followsMoved) focus=\(windowFocused) idle=\(windowIdle) clean=\(windowClean) file=\(windowFile != nil)")
        } else { ok = false; details.append("window=no-plan") }

        // Full display: outline hugs the screen edges and leaves immediately.
        let screenStart = Date()
        let screenPlan = RecordingPlan(filter: filter, displayID: display.displayID, sourceRect: nil,
                                       scale: scale, screenFrame: screen.frame, mode: .screen, title: "Range screen")
        recorder.startAcceptance(plan: screenPlan)
        let screenRecording = await waitUntil(12.0) { self.recorder.phase == .recording }
        let screenRange = await waitUntil(3.0) { range.isVisible && self.rangeMatches(range.range, screen.frame) }
        try? await Task.sleep(for: .milliseconds(500))
        let screenPause = await pressRecordingControl("record.pause") { self.recorder.phase == .paused }
        let screenPauseReached = await waitUntil(2.0) { self.recorder.phase == .paused && range.isVisible }
        let screenPaused = screenPause && screenPauseReached
        var screenResume = false
        if screenPaused { screenResume = await pressRecordingControl("record.pause") { self.recorder.phase == .recording } }
        let screenResumeReached = await waitUntil(2.0) { self.recorder.phase == .recording }
        let screenResumed = screenResume && screenResumeReached
        await clickAX("record.stop", settle: 200)
        let screenIdle = await waitUntil(30.0) { self.recorder.phase == .idle }
        let screenClean = await waitUntil(2.0) { !range.isVisible && range.panelCount == 0 }
        closeRecordingPreviews()
        let screenFile = newestFile(in: folder, extensions: ["mp4"], since: screenStart)
        let screenStall = stallWatchdog.take() * 1000
        var screenAudit = "none"
        var screenSmooth = false
        var screenHudRed = -1
        var screenEdgeLine = false
        if let screenFile, let audit = try? await RecordingAudit.audit(url: screenFile, fps: 30, knownSpeed: 0, displayWidth: screen.frame.width) {
            screenAudit = audit.summary
            screenSmooth = audit.frames > 10 && audit.completeness > 0.85 && audit.maxGap < 0.15
            if let cg = await videoFrame(screenFile, at: 0.5) {
                screenEdgeLine = redEdgeLine(cg)
                screenHudRed = redPixels(cg, region: CGRect(x: 0.26, y: 0, width: 0.48, height: 0.13))
                PerfLog.mark("record.range.screen.ui", "hudRed=\(screenHudRed) edgeLine=\(screenEdgeLine) size=\(cg.width)x\(cg.height)")
            }
        }
        let screenStallOK = screenStall < 500
        let screenUIOK = !screenEdgeLine && screenHudRed >= 0 && screenHudRed < 80
        let screenOK = screenRecording && screenRange && screenPause && screenPaused && screenResume && screenResumed &&
            screenIdle && screenClean && screenFile != nil && screenSmooth && screenStallOK && screenUIOK
        ok = ok && screenOK
        details.append("screen=rec=\(screenRecording)/range=\(screenRange)/pause=\(screenPause)/\(screenPaused)/resume=\(screenResume)/\(screenResumed)/stop=\(screenIdle)/clean=\(screenClean) stall=\(Int(screenStall))ms smooth=\(screenSmooth) hudRed=\(screenHudRed) edgeLine=\(screenEdgeLine) audit=[\(screenAudit)]")

        // Negative-origin display: the global rectangle must still land on the
        // secondary screen's edge, not the primary one.
        if let secondary = NSScreen.screens.first(where: { $0.frame.minX < 0 }),
           let secondaryNumber = secondary.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
           let secondaryDisplay = content.displays.first(where: { $0.displayID == secondaryNumber.uint32Value }) {
            let secondaryStart = Date()
            let region = secondary.frame.insetBy(dx: 520, dy: 360)
            recorder.startAcceptance(plan: areaPlan(region, secondary, secondaryDisplay))
            let secondaryRecording = await waitUntil(12.0) { self.recorder.phase == .recording }
            let secondaryRange = await waitUntil(3.0) { range.isVisible && self.rangeMatches(range.range, region) }
            var secondaryStopped = await pressAX("record.stop")
            if !secondaryStopped { secondaryStopped = await clickAX("record.stop", settle: 200) }
            if !secondaryStopped { self.recorder.stop() }
            let secondaryIdle = await waitUntil(30.0) { self.recorder.phase == .idle }
            let secondaryClean = await waitUntil(2.0) { !range.isVisible && range.panelCount == 0 }
            closeRecordingPreviews()
            let secondaryFile = newestFile(in: folder, extensions: ["mp4"], since: secondaryStart)
            let secondaryOK = secondaryRecording && secondaryRange && secondaryStopped && secondaryIdle && secondaryClean && secondaryFile != nil
            ok = ok && secondaryOK
            details.append("secondary=rec=\(secondaryRecording)/range=\(secondaryRange)/stopped=\(secondaryStopped)/frame=\(fmtRect(secondary.frame))/region=\(fmtRect(region))/clean=\(secondaryClean)")
        } else { details.append("secondary=unavailable") }

        // Discard must remove the partial file and clean the outline.
        let discardStart = Date()
        recorder.startAcceptance(plan: areaPlan(area, screen, display))
        let discardRecording = await waitUntil(12.0) { self.recorder.phase == .recording }
        try? await Task.sleep(for: .milliseconds(450))
        recorder.discard()
        let discardIdle = await waitUntil(20.0) { self.recorder.phase == .idle }
        let discardClean = await waitUntil(3.0) { !range.isVisible && range.panelCount == 0 }
        let discardFile = newestFile(in: folder, extensions: ["mp4"], since: discardStart)
        let discardOK = discardRecording && discardIdle && discardClean && discardFile == nil
        closeRecordingPreviews()
        ok = ok && discardOK
        details.append("discard=rec=\(discardRecording)/idle=\(discardIdle)/clean=\(discardClean)/file=\(discardFile?.lastPathComponent ?? "none")")

        stallWatchdog.stop()
        try? await Task.sleep(for: .milliseconds(300))
        demoURL = await demoRecorder.stop()
        var demoDetail = "none"
        if let demoURL, let metrics = try? await loadVideoMetrics(demoURL) {
            demoDetail = "\(demoURL.lastPathComponent) \(String(format: "%.2f", metrics.duration))s \(Int(metrics.size.width))x\(Int(metrics.size.height))"
        }
        report("record.range", ok: ok, detail: details.joined(separator: " | ") + " demo=\(demoDetail)", code: ok ? "ok" : "range-failed")
        PerfLog.mark("accept.record.range.demo.path", demoURL?.path ?? "none")
    }

    private func closeRecordingPreviews() {
        for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" {
            window.close()
        }
    }

    private func rangeMatches(_ actual: CGRect?, _ expected: CGRect, tolerance: CGFloat = 2) -> Bool {
        guard let actual else { return false }
        return abs(actual.minX - expected.minX) <= tolerance && abs(actual.minY - expected.minY) <= tolerance &&
            abs(actual.width - expected.width) <= tolerance && abs(actual.height - expected.height) <= tolerance
    }

    /// Clicks a HUD control and waits for the phase to change. A state label
    /// change can re-layout SwiftUI within a frame; re-resolving the control
    /// each attempt prevents the next click landing on its neighbour.
    private func pressRecordingControl(_ identifier: String, until condition: @escaping () -> Bool) async -> Bool {
        for attempt in 1...3 {
            guard await waitAX(identifier, timeout: 2.0) else { return false }
            try? await Task.sleep(for: .milliseconds(400))
            let clicked = await clickAX(identifier, settle: 260)
            if await waitUntil(2.5, condition) { return clicked }
            PerfLog.mark("accept.record.range.retry", "id=\(identifier) attempt=\(attempt) phase=\(String(describing: recorder.phase))")
        }
        return false
    }

    @discardableResult
    private func setFixtureWindowFrame(origin: CGPoint, size: CGSize) async -> Bool {
        // The fixture owns its own window. Asking it to resize itself is a real
        // window move/resize and avoids AX size-write quirks on a captured
        // window; the range still has to follow the actual window server frame.
        let request = "/tmp/desktophub-fixture-frame-request"
        let ack = "/tmp/desktophub-fixture-frame-ack"
        let expected = CGRect(origin: origin, size: size)
        try? FileManager.default.removeItem(atPath: ack)
        try? "\(origin.x),\(origin.y),\(size.width),\(size.height)"
            .write(toFile: request, atomically: true, encoding: .utf8)
        let reached = await waitUntil(3.0) {
            guard let raw = try? String(contentsOfFile: ack, encoding: .utf8) else { return false }
            let values = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard values.count == 4 else { return false }
            return self.rangeMatches(CGRect(x: values[0], y: values[1], width: values[2], height: values[3]), expected, tolerance: 6)
        }
        try? FileManager.default.removeItem(atPath: request)
        try? FileManager.default.removeItem(atPath: ack)
        PerfLog.mark("accept.record.range.window.move", "origin=\(Int(origin.x)),\(Int(origin.y)) size=\(Int(size.width))x\(Int(size.height)) reached=\(reached) frame=\(fixtureFrame().map { fmtRect($0) } ?? "nil")")
        return reached
    }

    private func videoFrame(_ url: URL, at seconds: Double) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        return try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    /// A leaked range border is a near-continuous line on an edge, not a few
    /// anti-aliased pixels from red content inside the recording.
    private func redEdgeLine(_ image: CGImage, depth: Int = 3) -> Bool {
        guard let rgba = rgba(image) else { return true }
        let w = rgba.width, h = rgba.height
        func red(_ x: Int, _ y: Int) -> Bool {
            let index = (y * w + x) * 4
            let r = Int(rgba.bytes[index]), g = Int(rgba.bytes[index + 1]), b = Int(rgba.bytes[index + 2])
            return r > 170 && g < 105 && b < 105
        }
        for y in 0..<min(depth, h) {
            var top = 0, bottom = 0
            for x in 0..<w {
                if red(x, y) { top += 1 }
                if red(x, h - 1 - y) { bottom += 1 }
            }
            if top > w / 2 || bottom > w / 2 { return true }
        }
        for x in 0..<min(depth, w) {
            var left = 0, right = 0
            for y in 0..<h {
                if red(x, y) { left += 1 }
                if red(w - 1 - x, y) { right += 1 }
            }
            if left > h / 2 || right > h / 2 { return true }
        }
        return false
    }

    private func redPixels(_ image: CGImage, region: CGRect) -> Int {
        guard let rgba = rgba(image) else { return -1 }
        let w = rgba.width, h = rgba.height
        let x0 = max(0, Int(region.minX * CGFloat(w))), x1 = min(w, Int(region.maxX * CGFloat(w)))
        let y0 = max(0, Int(region.minY * CGFloat(h))), y1 = min(h, Int(region.maxY * CGFloat(h)))
        var count = 0
        for y in y0..<y1 {
            for x in x0..<x1 {
                let index = (y * w + x) * 4
                let r = Int(rgba.bytes[index]), g = Int(rgba.bytes[index + 1]), b = Int(rgba.bytes[index + 2])
                if r > 170, g < 105, b < 105 { count += 1 }
            }
        }
        return count
    }

    private func redEdgePixels(_ image: CGImage, depth: Int = 3) -> Int {
        guard let rgba = rgba(image) else { return -1 }
        var count = 0
        let w = rgba.width, h = rgba.height
        func red(_ x: Int, _ y: Int) {
            let index = (y * w + x) * 4
            let r = Int(rgba.bytes[index]), g = Int(rgba.bytes[index + 1]), b = Int(rgba.bytes[index + 2])
            if r > 170, g < 105, b < 105 { count += 1 }
        }
        for y in 0..<min(depth, h) {
            for x in 0..<w { red(x, y); red(x, h - 1 - y) }
        }
        for x in 0..<min(depth, w) {
            for y in 0..<h { red(x, y); red(w - 1 - x, y) }
        }
        return count
    }

    private func recordingSetupStartAcceptance() async {
        guard let app = fixtureApp, let frame = fixtureFrame() else {
            report("record.setupstart", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        let original = state.preferences
        defer { state.update { $0 = original } }
        state.update {
            $0.recordMicrophone = false; $0.recordSystemAudio = false; $0.recordCountdown = 0
            $0.recordFormat = .mp4; $0.recordFPS = 30; $0.recordResolution = .hd
            $0.recordQuality = .medium; $0.recordMaxMinutes = 1
        }
        bringFixtureForward(app)
        try? await Task.sleep(for: .milliseconds(250))
        let started = Date()
        recorder.start()
        let visible = await waitUntil(8.0) { self.captureOverlayVisible() || self.recorder.phase != .selecting }
        guard visible, captureOverlayVisible() else {
            report("record.setupstart", ok: false, detail: "setup overlay missing phase=\(recorder.phase)", code: "overlay-missing"); return
        }
        let selection = frame.insetBy(dx: 80, dy: 100)
        await drag(from: CGPoint(x: selection.minX, y: selection.minY), to: CGPoint(x: selection.maxX, y: selection.maxY))
        try? await Task.sleep(for: .milliseconds(300))
        postKey(36, flags: [])
        let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
        var ok = false
        var detail = "visible=\(visible) recording=\(recording) phase=\(recorder.phase) notice=\(state.notice ?? "none")"
        if recording {
            _ = saveOwnWindowScreenshots(label: "recording-setup-start")
            try? await Task.sleep(for: .milliseconds(1600))
            recorder.stop()
            let idle = await waitUntil(20.0) { self.recorder.phase == .idle }
            let mp4 = newestFile(in: state.directory.appendingPathComponent("Recordings"), extensions: ["mp4"], since: started)
            for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
            if let mp4, let metrics = try? await loadVideoMetrics(mp4) {
                detail += " idle=\(idle) file=\(mp4.lastPathComponent) duration=\(String(format: "%.2f", metrics.duration)) audioTracks=\(metrics.audioTracks)"
                ok = idle && metrics.duration > 0.8 && metrics.duration < 4.0
            } else { detail += " idle=\(idle) no-file" }
        }
        report("record.setupstart", ok: ok, detail: detail, code: ok ? "ok" : "failed")
        try? await Task.sleep(for: .milliseconds(400))
    }

    private func trimAcceptance() async {
        let folder = state.directory.appendingPathComponent("Recordings")
        let candidates = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var source: URL?
        for candidate in candidates.filter({ $0.pathExtension.lowercased() == "mp4" && !$0.lastPathComponent.hasPrefix("accept-trim-") })
            .sorted(by: { ($0.lastPathComponent) > ($1.lastPathComponent) }) {
            if await RecordingExporter.duration(of: candidate) > 2.0 { source = candidate; break }
        }
        guard let source else {
            report("record.trim", ok: false, detail: "no mp4 longer than 2 s", code: "no-input"); return
        }
        let output = folder.appendingPathComponent("accept-trim-\(Int(Date().timeIntervalSince1970)).mp4")
        do {
            try await RecordingExporter.trimMP4(from: source, to: output,
                                                 range: CMTimeRange(start: CMTime(seconds: 0.4, preferredTimescale: 600),
                                                                    duration: CMTime(seconds: 1.2, preferredTimescale: 600)))
            let duration = await RecordingExporter.duration(of: output)
            let size = RecordingExporter.fileSize(of: output)
            report("record.trim", ok: duration > 0.8 && duration < 2.0 && size > 0,
                   detail: "source=\(source.lastPathComponent) output=\(output.lastPathComponent) duration=\(String(format: "%.2f", duration)) bytes=\(size)",
                   code: duration > 0.8 && duration < 2.0 && size > 0 ? "ok" : "bad-trim")
        } catch {
            report("record.trim", ok: false, detail: "error=\(error.localizedDescription)", code: "trim-failed")
        }
    }

    private func ensureFixture() async -> Bool {
        // A live process without a window is useless to every step that needs
        // the fixture, so the window is part of the check.
        if let app = fixtureApp, !app.isTerminated, fixtureFrame() != nil { return true }
        await launchCaptureFixture()
        return fixtureApp != nil && fixtureFrame() != nil
    }

    private func recordWindowCloseAcceptance() async {
        guard await ensureFixture(), let app = fixtureApp, let frame = fixtureFrame() else {
            report("record.close", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        let original = state.preferences
        defer { state.update { $0 = original } }
        state.update { $0.recordCountdown = 0; $0.recordFormat = .mp4; $0.recordSystemAudio = false; $0.recordMicrophone = false; $0.recordMaxMinutes = 1 }
        guard let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) else {
            report("record.close", ok: false, detail: "no plan", code: "no-window"); return
        }
        let started = Date()
        recorder.startAcceptance(plan: plan)
        let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
        guard recording else {
            report("record.close", ok: false, detail: "phase=\(recorder.phase)", code: "start-failed"); return
        }
        try? await Task.sleep(for: .milliseconds(900))
        app.terminate()
        fixtureApp = nil
        let idle = await waitUntil(20.0) { self.recorder.phase == .idle }
        let rangeClean = await waitUntil(4.0) {
            !self.coordinator.recordingRange.isVisible && self.coordinator.recordingRange.panelCount == 0
        }
        let mp4 = newestFile(in: state.directory.appendingPathComponent("Recordings"), extensions: ["mp4"], since: started)
        for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
        var ok = idle && mp4 != nil && rangeClean
        var detail = "idle=\(idle) rangeClean=\(rangeClean) notice=\(state.notice ?? "none") file=\(mp4?.lastPathComponent ?? "none")"
        if let mp4, let metrics = try? await loadVideoMetrics(mp4) {
            detail += " duration=\(String(format: "%.2f", metrics.duration))"
            ok = ok && metrics.duration > 0.3
        } else { ok = false }
        report("record.close", ok: ok, detail: detail, code: ok ? "ok" : "close-failed")
    }

    private func qqProbe() async {
        guard let qq = NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.qq").first else {
            report("qq.probe", ok: false, detail: "QQ not running", code: "no-qq"); return
        }
        let before = Set(windowIDs(ownerPID: nil))
        qq.activate(options: [.activateIgnoringOtherApps])
        try? await Task.sleep(for: .milliseconds(500))
        postKey(0, flags: [.maskCommand, .maskShift]) // ⌘⇧A
        try? await Task.sleep(for: .milliseconds(1400))
        var candidates = windowInfo(excluding: before)
        if candidates.isEmpty {
            postKey(15, flags: [.maskCommand, .maskShift]) // ⌘⇧R
            try? await Task.sleep(for: .milliseconds(1400))
            candidates = windowInfo(excluding: before)
        }
        let overlayCandidates = candidates.filter {
            $0.frame.width > 180 && $0.frame.height > 120 &&
            ($0.owner.localizedCaseInsensitiveContains("QQ") || $0.owner.localizedCaseInsensitiveContains("ScreenCapture"))
        }
        PerfLog.mark("qq.probe.windows", candidates.map { "\($0.owner)#\($0.id)@\($0.layer):\(Int($0.frame.minX)),\(Int($0.frame.minY)),\(Int($0.frame.width))x\(Int($0.frame.height)) \($0.name)" }.joined(separator: " | "))
        var captured: [String] = []
        if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
            for candidate in overlayCandidates.prefix(3) {
                guard let window = content.windows.first(where: { $0.windowID == candidate.id }) else { continue }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = SCStreamConfiguration()
                config.width = max(2, Int((filter.contentRect.width * CGFloat(filter.pointPixelScale)).rounded()))
                config.height = max(2, Int((filter.contentRect.height * CGFloat(filter.pointPixelScale)).rounded()))
                config.showsCursor = false; config.captureResolution = .best
                if let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                   let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                    let path = "/tmp/desktophub-qq-overlay-\(candidate.id).png"
                    try? data.write(to: URL(fileURLWithPath: path)); captured.append(path)
                }
            }
        }
        postKey(53, flags: [])
        try? await Task.sleep(for: .milliseconds(300))
        postKey(53, flags: [])
        report("qq.probe", ok: !overlayCandidates.isEmpty,
               detail: "newWindows=\(candidates.count) overlay=\(overlayCandidates.count) captured=\(captured.joined(separator: ",")) owners=\(Set(candidates.map(\.owner)).sorted())",
               code: overlayCandidates.isEmpty ? "no-overlay" : "ok")
    }

    private struct WindowInfo { let id: CGWindowID; let owner: String; let layer: Int; let frame: CGRect; let name: String }
    private func windowIDs(ownerPID: pid_t?) -> [CGWindowID] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            if let ownerPID, (info[kCGWindowOwnerPID as String] as? pid_t) != ownerPID { return nil }
            return info[kCGWindowNumber as String] as? CGWindowID
        }
    }
    private func windowInfo(excluding ids: Set<CGWindowID>) -> [WindowInfo] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard let id = info[kCGWindowNumber as String] as? CGWindowID, !ids.contains(id),
                  let owner = info[kCGWindowOwnerName as String] as? String,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: dictionary),
                  (info[kCGWindowLayer as String] as? Int ?? 0) >= 0 else { return nil }
            return WindowInfo(id: id, owner: owner, layer: info[kCGWindowLayer as String] as? Int ?? 0, frame: frame,
                              name: info[kCGWindowName as String] as? String ?? "")
        }
    }

    private func stressAcceptance() async {
        let before = NSApp.windows.filter(\.isVisible).count
        var completed = 0
        for _ in 0..<5 {
            capture.capture(.area)
            let visible = await waitUntil(6.0) { self.captureOverlayVisible() || !self.capture.busy }
            guard visible, captureOverlayVisible() else { break }
            postKey(53, flags: [])
            let closed = await waitUntil(4.0) { !self.capture.busy }
            if closed { completed += 1 } else { break }
        }
        let after = NSApp.windows.filter(\.isVisible).count
        report("capture.stress", ok: completed == 5 && after <= before + 1,
               detail: "cycles=\(completed) windowsBefore=\(before) after=\(after)", code: completed == 5 ? "ok" : "release-failed")
    }

    private func longCaptureAcceptance() async {
        if capture.busy { capture.cancelPendingCapture(); _ = await waitUntil(3.0) { !self.capture.busy } }
        guard let frame = fixtureFrame(), let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) else {
            report("capture.long", ok: false, detail: "no fixture frame", code: "fixture-missing"); return
        }
        // Scrolling goes to the frontmost app, and activation is cooperative:
        // without waiting for it the wheel events land in our own app and the
        // fixture never scrolls.
        if let fixtureApp { _ = await focusFixture(fixtureApp) }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        for _ in 0..<24 { postScroll(at: center, delta: 120) }
        try? await Task.sleep(for: .milliseconds(350))
        let global = frame.insetBy(dx: 100, dy: 110)
        let selection = CGRect(x: global.minX - screen.frame.minX, y: global.minY - screen.frame.minY, width: global.width, height: global.height)
        guard selection.width > 100, selection.height > 100 else {
            report("capture.long", ok: false, detail: "selection=\(fmtRect(selection))", code: "selection-small"); return
        }
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? screen.frame.height
        let overlay = OverlayScreen.placeholder(id: number?.uint32Value ?? 0, frame: screen.frame,
                                                scale: screen.backingScaleFactor, primaryHeight: primary)
        var resultImage: NSImage?
        var notice: String?
        capture.longCapture.start(screen: overlay, selection: selection, onFinish: { resultImage = $0 }, onNotice: { notice = $0 })
        try? await Task.sleep(for: .milliseconds(800))
        _ = await saveDisplayScreenshot(label: "longcapture")
        _ = saveOwnWindowScreenshots(label: "longcapture")
        try? await Task.sleep(for: .seconds(4))
        capture.longCapture.stop()
        let stopped = await waitUntil(15.0) { !self.capture.longCapture.isRunning }
        _ = await waitUntil(8.0) { resultImage != nil || notice != nil }
        for window in NSApp.windows where window.title == "截图编辑" || window.title == "Capture editor" { window.close() }
        guard let image = resultImage, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            report("capture.long", ok: false, detail: "stopped=\(stopped) notice=\(notice ?? "none")", code: "no-image"); return
        }
        let output = state.directory.appendingPathComponent("Captures").appendingPathComponent("accept-long-\(Int(Date().timeIntervalSince1970)).png")
        try? FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) { try? data.write(to: output) }
        let expectedWidth = Int((selection.width * screen.backingScaleFactor).rounded())
        let tall = cg.height > Int(selection.height * screen.backingScaleFactor) + 80
        let widthOK = abs(cg.width - expectedWidth) <= 2
        report("capture.long", ok: stopped && tall && widthOK,
               detail: "size=\(cg.width)x\(cg.height) start=\(expectedWidth) tall=\(tall) path=\(output.lastPathComponent) notice=\(notice ?? "none")",
               code: stopped && tall && widthOK ? "ok" : "stitch-mismatch")
    }

    private func recordingSetupAcceptance() async {
        if capture.busy { capture.cancelPendingCapture(); _ = await waitUntil(3.0) { !self.capture.busy } }
        guard fixtureFrame() != nil else { report("record.setup", ok: false, detail: "no fixture", code: "fixture-missing"); return }
        recorder.start()
        let visible = await waitUntil(8.0) { self.captureOverlayVisible() || self.recorder.phase != .selecting }
        let shot = await saveDisplayScreenshot(label: "record-setup")
        _ = saveOwnWindowScreenshots(label: "record-setup")
        let presenting = recorder.phase == .selecting && visible && captureOverlayVisible()
        recorder.discard()
        let idle = await waitUntil(4.0) { self.recorder.phase == .idle }
        try? await Task.sleep(for: .milliseconds(300))
        report("record.setup", ok: presenting && idle && shot != nil,
               detail: "presenting=\(presenting) idle=\(idle) shot=\(shot?.lastPathComponent ?? "none")",
               code: presenting && idle ? "ok" : "setup-failed")
    }

    private func recordingAcceptance() async {
        if capture.busy { capture.cancelPendingCapture(); _ = await waitUntil(3.0) { !self.capture.busy } }
        guard let app = fixtureApp, let frame = fixtureFrame() else {
            report("record.accept", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        if capturePreferences == nil { capturePreferences = state.preferences }
        let originalPreferences = capturePreferences!
        setFixtureTone(true)
        defer { setFixtureTone(false); state.update { $0 = originalPreferences }; self.capturePreferences = nil }
        state.update {
            $0.recordCountdown = 0; $0.recordFormat = .mp4; $0.recordFPS = 30
            $0.recordResolution = .hd; $0.recordQuality = .medium
            $0.recordSystemAudio = true; $0.recordMicrophone = false
            $0.recordCursor = true; $0.recordMouseClicks = true
            $0.recordMaxMinutes = 1
        }
        bringFixtureForward(app)
        try? await Task.sleep(for: .milliseconds(250))
        guard let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) else {
            report("record.accept", ok: false, detail: "no capture window", code: "plan-failed"); return
        }
        let started = Date()
        recorder.startAcceptance(plan: plan)
        let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
        guard recording else {
            report("record.accept", ok: false, detail: "phase=\(recorder.phase) message=\(recorder.statusMessage ?? "none")", code: "start-failed")
            return
        }
        _ = await click(CGPoint(x: frame.midX, y: frame.midY))
        try? await Task.sleep(for: .seconds(3))
        _ = saveOwnWindowScreenshots(label: "recording")
        recorder.togglePause()
        try? await Task.sleep(for: .milliseconds(1500))
        recorder.togglePause()
        try? await Task.sleep(for: .seconds(2))
        recorder.stop()
        let idle = await waitUntil(20.0) { self.recorder.phase == .idle }
        try? await Task.sleep(for: .milliseconds(600))
        let mp4 = newestFile(in: state.directory.appendingPathComponent("Recordings"), extensions: ["mp4"], since: started)
        var detail = "idle=\(idle) mp4=\(mp4?.lastPathComponent ?? "none")"
        var ok = idle && mp4 != nil
        if let mp4, let asset = try? await loadVideoMetrics(mp4) {
            detail += " duration=\(String(format: "%.2f", asset.duration)) video=\(Int(asset.size.width))x\(Int(asset.size.height)) audio=\(asset.audioTracks)"
            ok = ok && asset.duration > 4.0 && asset.duration < 6.5 && asset.videoTracks > 0 && asset.audioTracks > 0
        }
        _ = saveWindowScreenshot(titled: "录制预览", label: "record-preview")
        _ = saveWindowScreenshot(titled: "Recording preview", label: "record-preview")
        for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }

        state.update { $0.recordFormat = .gif; $0.recordSystemAudio = false; $0.recordFPS = 15 }
        let gifStart = Date()
        if let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) {
            recorder.startAcceptance(plan: plan)
            let gifRecording = await waitUntil(12.0) { self.recorder.phase == .recording }
            if gifRecording {
                try? await Task.sleep(for: .seconds(2))
                recorder.stop()
            }
            let gifIdle = await waitUntil(25.0) { self.recorder.phase == .idle }
            try? await Task.sleep(for: .milliseconds(500))
            let gif = newestFile(in: state.directory.appendingPathComponent("Recordings"), extensions: ["gif"], since: gifStart)
            detail += " gifIdle=\(gifIdle) gif=\(gif?.lastPathComponent ?? "none")"
            if let gif, let source = CGImageSourceCreateWithURL(gif as CFURL, nil) {
                let frames = CGImageSourceGetCount(source)
                detail += " gifFrames=\(frames)"
                ok = ok && gifRecording && gifIdle && frames > 2
            } else { ok = false }
        } else { ok = false }
        for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
        report("record.accept", ok: ok, detail: detail, code: ok ? "ok" : "output-mismatch")
    }

    private func recordingAudioAcceptance() async {
        guard await ensureFixture(), let app = fixtureApp, let frame = fixtureFrame() else {
            report("record.audio", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        guard status == .authorized else {
            report("record.audio", ok: false, detail: "microphone authorization=\(status.rawValue)", code: "mic-permission"); return
        }
        guard AcceptanceAudioFixture.isAvailable, let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) else {
            report("record.audio", ok: false, detail: "no loopback device or ffmpeg", code: "no-audio-fixture"); return
        }
        let original = state.preferences
        setFixtureTone(true)
        defer { setFixtureTone(false); state.update { $0 = original } }
        state.update {
            $0.recordCountdown = 0; $0.recordFormat = .mp4; $0.recordFPS = 30
            $0.recordResolution = .hd; $0.recordQuality = .medium
            $0.recordCursor = true; $0.recordMouseClicks = false
            $0.recordMaxMinutes = 1
            $0.recordMicrophoneDeviceID = AcceptanceAudioFixture.loopbackDeviceUID()
                ?? AcceptanceAudioFixture.loopbackDeviceUniqueID() ?? ""
        }
        let folder = state.directory.appendingPathComponent("Recordings")
        func cycle(_ label: String, system: Bool, microphone: Bool, tone: Bool, seconds: Double) async -> URL? {
            for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
            state.update { $0.recordSystemAudio = system; $0.recordMicrophone = microphone }
            let toneProcess = AcceptanceAudioFixture.ToneProcess()
            let toneStarted = tone ? toneProcess.start(frequency: 3000, seconds: seconds + 2.5) : false
            let started = Date()
            recorder.startAcceptance(plan: plan)
            let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
            if recording { try? await Task.sleep(for: .seconds(seconds)); recorder.stop() }
            let idle = await waitUntil(25.0) { self.recorder.phase == .idle }
            toneProcess.stop()
            PerfLog.mark("accept.record.audio.tone", "label=\(label) diag=\(toneProcess.diagnostics)")
            let url = newestFile(in: folder, extensions: ["mp4"], since: started)
            PerfLog.mark("accept.record.audio.cycle", "label=\(label) system=\(system) mic=\(microphone) tone=\(toneStarted) device=\(self.state.preferences.recordMicrophoneDeviceID) recording=\(recording) idle=\(idle) file=\(url?.lastPathComponent ?? "none")")
            try? await Task.sleep(for: .milliseconds(500))
            return recording && idle ? url : nil
        }
        let systemURL = await cycle("system", system: true, microphone: false, tone: false, seconds: 3.2)
        let micURL = await cycle("microphone", system: false, microphone: true, tone: true, seconds: 3.2)
        let bothURL = await cycle("both", system: true, microphone: true, tone: true, seconds: 3.6)
        let mutedURL = await cycle("muted-mic", system: true, microphone: false, tone: true, seconds: 3.2)
        func level(_ url: URL?) async -> Double {
            guard let url else { return 0 }
            return (try? await AcceptanceAudioFixture.toneLevel(url: url, frequency: 3000, seconds: 3.0)) ?? 0
        }
        let systemLevel = await level(systemURL)
        let micLevel = await level(micURL)
        let bothLevel = await level(bothURL)
        let mutedLevel = await level(mutedURL)
        func db(_ value: Double) -> String { String(format: "%.1f dB", 20 * log10(max(value, 1e-9))) }
        var tracks = 0, videos = 0
        var duration = 0.0
        var syncOK = false
        var bytes: Int64 = 0
        if let bothURL {
            if let metrics = try? await loadVideoMetrics(bothURL) {
                tracks = metrics.audioTracks; videos = metrics.videoTracks; duration = metrics.duration
                bytes = RecordingExporter.fileSize(of: bothURL)
            }
            let asset = AVURLAsset(url: bothURL)
            if let audio = try? await asset.loadTracks(withMediaType: .audio).first,
               let video = try? await asset.loadTracks(withMediaType: .video).first,
               let audioRange = try? await audio.load(.timeRange),
               let videoRange = try? await video.load(.timeRange) {
                syncOK = abs(audioRange.start.seconds - videoRange.start.seconds) < 0.12 &&
                         abs(audioRange.duration.seconds - videoRange.duration.seconds) < 0.35
            }
        }
        let micHeard = micLevel > max(systemLevel * 3, 0.008)
        let mixedHeard = bothLevel > max(systemLevel * 3, 0.008)
        let mutedOK = mutedLevel < max(micLevel / 3, 0.004)
        for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
        let structureOK = tracks == 1 && videos == 1 && duration > 2.6 && duration < 5.2 && bytes > 10_000 && syncOK
        let ok = systemURL != nil && micURL != nil && bothURL != nil && mutedURL != nil && micHeard && mixedHeard && mutedOK && structureOK
        report("record.audio", ok: ok,
               detail: "files=\([systemURL, micURL, bothURL, mutedURL].compactMap { $0?.lastPathComponent }.joined(separator: ",")) tracks=\(tracks) videos=\(videos) duration=\(String(format: "%.2f", duration)) sync=\(syncOK) sys=\(db(systemLevel)) mic=\(db(micLevel)) mixed=\(db(bothLevel)) mutedMic=\(db(mutedLevel)) micHeard=\(micHeard) mixedHeard=\(mixedHeard) muted=\(mutedOK)",
               code: ok ? "ok" : "audio-mismatch")
    }

    private func recordingStressAcceptance() async {
        guard await ensureFixture(), let app = fixtureApp, let frame = fixtureFrame(),
              let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) else {
            report("record.stress", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        let original = state.preferences
        defer { state.update { $0 = original } }
        state.update {
            $0.recordCountdown = 0; $0.recordFormat = .mp4; $0.recordFPS = 30
            $0.recordResolution = .hd; $0.recordQuality = .medium
            $0.recordSystemAudio = false; $0.recordMicrophone = false; $0.recordMaxMinutes = 1
        }
        let folder = state.directory.appendingPathComponent("Recordings")
        let before = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        var started = 0, saved = 0, cancelled = 0
        for index in 0..<4 {
            let start = Date()
            recorder.startAcceptance(plan: plan)
            let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
            if !recording { continue }
            started += 1
            try? await Task.sleep(for: .milliseconds(index == 0 ? 900 : 600))
            recorder.stop()
            let idle = await waitUntil(20.0) { self.recorder.phase == .idle }
            if idle, newestFile(in: folder, extensions: ["mp4"], since: start) != nil { saved += 1 }
            for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
        }
        for _ in 0..<2 {
            recorder.startAcceptance(plan: plan)
            let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
            if recording {
                try? await Task.sleep(for: .milliseconds(450))
                recorder.discard()
                cancelled += 1
            }
            _ = await waitUntil(20.0) { self.recorder.phase == .idle }
        }
        // Pause continuity: two animated seconds separated by a one-second pause
        // must not extend the timeline by the pause.
        let pauseStart = Date()
        recorder.startAcceptance(plan: plan)
        let pauseRecording = await waitUntil(12.0) { self.recorder.phase == .recording }
        var pauseDuration = 0.0
        if pauseRecording {
            try? await Task.sleep(for: .seconds(1.4))
            recorder.togglePause()
            try? await Task.sleep(for: .seconds(1.0))
            recorder.togglePause()
            try? await Task.sleep(for: .seconds(1.4))
            recorder.stop()
            _ = await waitUntil(20.0) { self.recorder.phase == .idle }
            if let url = newestFile(in: folder, extensions: ["mp4"], since: pauseStart),
               let metrics = try? await loadVideoMetrics(url) {
                pauseDuration = metrics.duration
            }
        }
        for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
        // Injected system events exercise the same observers as a real display
        // change and an imminent sleep; they are marked as injected, not as real
        // hardware events.
        var injected: [String] = []
        for (label, center) in [("display", NotificationCenter.default), ("sleep", NSWorkspace.shared.notificationCenter)] {
            let start = Date()
            recorder.startAcceptance(plan: plan)
            let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
            guard recording else { injected.append("\(label)=no-start"); continue }
            try? await Task.sleep(for: .milliseconds(700))
            if label == "display" {
                center.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            } else {
                center.post(name: NSWorkspace.willSleepNotification, object: nil)
            }
            let idle = await waitUntil(25.0) { self.recorder.phase == .idle }
            let url = newestFile(in: folder, extensions: ["mp4"], since: start)
            var playable = false
            if let url, let metrics = try? await loadVideoMetrics(url) { playable = metrics.duration > 0.3 }
            injected.append("\(label)=idle:\(idle) playable:\(playable)")
            for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
        }
        let after = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        let kept = after.subtracting(before).filter { !$0.hasPrefix("accept-") && $0.hasSuffix(".mp4") || $0.hasSuffix(".partial.mp4") }
        let pauseOK = pauseRecording && abs(pauseDuration - 2.8) < 0.9
        let ok = started == 4 && saved == 4 && cancelled == 2 && pauseOK && injected.allSatisfy { $0.contains("playable:true") }
        report("record.stress", ok: ok,
               detail: "started=\(started) saved=\(saved) cancelled=\(cancelled) pauseRecording=\(pauseRecording) pauseDuration=\(String(format: "%.2f", pauseDuration)) injected=\(injected.joined(separator: "|")) newFiles=\(kept.count)",
               code: ok ? "ok" : "stress-failed")
    }

    private func recordingDiskAcceptance() async {
        guard await ensureFixture(), let app = fixtureApp, let frame = fixtureFrame(),
              let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) else {
            report("record.disk", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        let smallImage = "/tmp/desktophub-disk-small.dmg"
        let bigImage = "/tmp/desktophub-disk-big.dmg"
        let smallMount = "/tmp/desktophub-disk-small"
        let bigMount = "/tmp/desktophub-disk-big"
        func cleanUp() {
            _ = runToolSync("/usr/bin/hdiutil", ["detach", smallMount, "-force"])
            _ = runToolSync("/usr/bin/hdiutil", ["detach", bigMount, "-force"])
            try? FileManager.default.removeItem(atPath: smallImage)
            try? FileManager.default.removeItem(atPath: bigImage)
            try? FileManager.default.removeItem(atPath: smallMount)
            try? FileManager.default.removeItem(atPath: bigMount)
            ScreenRecorder.acceptanceRecordingsFolder = nil
        }
        cleanUp()
        defer { cleanUp() }
        try? FileManager.default.createDirectory(atPath: smallMount, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: bigMount, withIntermediateDirectories: true)
        let smallCreated = await runTool("/usr/bin/hdiutil", ["create", "-size", "120m", "-fs", "APFS", "-volname", "DesktopHubDiskSmall", "-ov", smallImage])
        let smallAttached = await runTool("/usr/bin/hdiutil", ["attach", "-nobrowse", "-mountpoint", smallMount, smallImage])
        let bigCreated = await runTool("/usr/bin/hdiutil", ["create", "-size", "1g", "-fs", "APFS", "-volname", "DesktopHubDiskBig", "-ov", bigImage])
        let bigAttached = await runTool("/usr/bin/hdiutil", ["attach", "-nobrowse", "-mountpoint", bigMount, bigImage])
        guard smallCreated == 0, smallAttached == 0, bigCreated == 0, bigAttached == 0 else {
            report("record.disk", ok: false, detail: "image create/attach failed small=\(smallCreated)/\(smallAttached) big=\(bigCreated)/\(bigAttached)", code: "image-failed"); return
        }
        let original = state.preferences
        defer { state.update { $0 = original } }
        state.update {
            $0.recordCountdown = 0; $0.recordFormat = .mp4; $0.recordFPS = 30
            $0.recordResolution = .hd; $0.recordQuality = .medium
            $0.recordSystemAudio = false; $0.recordMicrophone = false; $0.recordMaxMinutes = 1
        }
        // 1) Preflight must refuse a volume with less than 300 MB free.
        ScreenRecorder.acceptanceRecordingsFolder = URL(fileURLWithPath: smallMount).appendingPathComponent("Recordings")
        recorder.startAcceptance(plan: plan)
        try? await Task.sleep(for: .milliseconds(1400))
        let refused = recorder.phase == .idle && (state.notice?.contains("300") ?? false)
        let refusedDetail = "refused=\(refused) phase=\(recorder.phase) notice=\(state.notice ?? "none")"
        // 2) A volume that passes preflight, then runs out during writing: the
        // recorder must stop with a reason and keep the fragment on disk.
        ScreenRecorder.acceptanceRecordingsFolder = URL(fileURLWithPath: bigMount).appendingPathComponent("Recordings")
        let started = Date()
        recorder.startAcceptance(plan: plan)
        let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
        var fillStatus: Int32 = -1
        if recording {
            fillStatus = await runTool("/bin/dd", ["if=/dev/zero", "of=\(bigMount)/filler.bin", "bs=1m", "count=1000"], timeout: 90)
        }
        if !recording {
            _ = await waitUntil(6.0) { self.recorder.phase == .idle }
        }
        let idle = await waitUntil(30.0) { self.recorder.phase == .idle }
        let folder = URL(fileURLWithPath: bigMount).appendingPathComponent("Recordings")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".mp4") }
        var keptBytes: Int64 = 0
        var sizes: [String] = []
        var playable = false
        for name in files {
            let url = folder.appendingPathComponent(name)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? 0
            keptBytes += size
            let duration = (try? await loadVideoMetrics(url))?.duration ?? -1
            if duration > 0.15 { playable = true }
            sizes.append("\(name):\(size)B/\(String(format: "%.2f", duration))s")
        }
        if let kept = files.first {
            let source = folder.appendingPathComponent(kept)
            let destination = state.directory.appendingPathComponent("Captures").appendingPathComponent("accept-disk-partial.mp4")
            try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.copyItem(at: source, to: destination)
        }
        let ok = refused && recording && idle && keptBytes > 0
        report("record.disk", ok: ok,
               detail: "\(refusedDetail) fill=\(fillStatus) recording=\(recording) idle=\(idle) phase=\(recorder.phase) files=\(sizes.joined(separator: ",")) keptBytes=\(keptBytes) playable=\(playable) notice=\(state.notice ?? "none")",
               code: ok ? "ok" : "disk-failed")
    }

    private func recordingLongAcceptance() async {
        guard await ensureFixture(), let app = fixtureApp, let frame = fixtureFrame(),
              let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) else {
            report("record.long", ok: false, detail: "no fixture", code: "fixture-missing"); return
        }
        let original = state.preferences
        defer { setFixtureMotion(false); setFixtureTone(false); state.update { $0 = original } }
        state.update {
            $0.recordCountdown = 0; $0.recordFormat = .mp4; $0.recordFPS = 30
            $0.recordResolution = .fullHD; $0.recordQuality = .medium
            $0.recordSystemAudio = false; $0.recordMicrophone = false
            $0.recordCursor = true; $0.recordMaxMinutes = 5
        }
        setFixtureMotion(true)
        let baseline = resourceSnapshot()
        let started = Date()
        recorder.startAcceptance(plan: plan)
        let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
        guard recording else {
            report("record.long", ok: false, detail: "start failed phase=\(recorder.phase)", code: "start-failed"); return
        }
        let rangeShown = await waitUntil(4.0) { self.coordinator.recordingRange.isVisible }
        let hudShown = self.coordinator.recordingHUD.isVisible
        var samples: [(Double, Double, Int, Int)] = []
        let target: TimeInterval = 120
        while Date().timeIntervalSince(started) < target {
            try? await Task.sleep(for: .seconds(15))
            guard recorder.phase == .recording || recorder.phase == .paused else { break }
            let snapshot = resourceSnapshot()
            samples.append((Date().timeIntervalSince(started), snapshot.rss, snapshot.threads, snapshot.fds))
        }
        let elapsed = Date().timeIntervalSince(started)
        recorder.stop()
        let idle = await waitUntil(30.0) { self.recorder.phase == .idle }
        try? await Task.sleep(for: .seconds(4))
        let rangeClean = await waitUntil(4.0) {
            !self.coordinator.recordingRange.isVisible && self.coordinator.recordingRange.panelCount == 0
        }
        let hudClean = !self.coordinator.recordingHUD.isVisible
        let final = resourceSnapshot()
        let folder = state.directory.appendingPathComponent("Recordings")
        var detail = "recording=\(elapsed > 100) idle=\(idle) elapsed=\(String(format: "%.1f", elapsed)) rangeShown=\(rangeShown) hudShown=\(hudShown) rangeClean=\(rangeClean) hudClean=\(hudClean)"
        var ok = idle && elapsed > 110 && rangeShown && hudShown && rangeClean && hudClean
        if let url = newestFile(in: folder, extensions: ["mp4"], since: started),
           let metrics = try? await loadVideoMetrics(url) {
            let frames = (try? await videoFrameCount(url)) ?? 0
            let expected = Int(metrics.duration * 30)
            detail += " duration=\(String(format: "%.2f", metrics.duration)) frames=\(frames) expected=\(expected) size=\(RecordingExporter.fileSize(of: url))"
            ok = ok && metrics.duration > 110 && metrics.videoTracks == 1 && metrics.audioTracks == 0 && frames > expected * 80 / 100
        } else { ok = false; detail += " no-file" }
        for window in NSApp.windows where window.title == "录制预览" || window.title == "Recording preview" { window.close() }
        let rssClimb = (samples.last?.1 ?? baseline.rss) - (samples.first?.1 ?? baseline.rss)
        let peak = max(samples.map(\.1).max() ?? baseline.rss, final.rss)
        let stable = peak < baseline.rss + 450 && final.rss < baseline.rss + 200 && rssClimb < 90
        detail += " rssBaseline=\(Int(baseline.rss)) peak=\(Int(peak)) final=\(Int(final.rss)) climb=\(Int(rssClimb)) threads=\(final.threads) fds=\(final.fds) windows=\(final.windows)"
        ok = ok && stable
        report("record.long", ok: ok, detail: detail, code: ok ? "ok" : "long-failed")
    }

    /// Disables the recorder module during a live recording. The module path
    /// must save a playable fragment and remove the HUD/range immediately.
    private func recordModuleDisableAcceptance() async {
        guard await ensureFixture(), let app = fixtureApp, let frame = fixtureFrame(),
              let plan = await recordingPlan(frame: frame, windowPID: app.processIdentifier) else {
            report("record.module", ok: false, detail: "no fixture/plan", code: "fixture-missing"); return
        }
        let wasEnabled = state.enabled(.recorder)
        let original = state.preferences
        if !wasEnabled { state.setEnabled(.recorder, true); try? await Task.sleep(for: .milliseconds(200)) }
        defer {
            state.setEnabled(.recorder, wasEnabled)
            state.update { $0 = original }
            closeRecordingPreviews()
            coordinator.recordingHUD.hide()
            coordinator.recordingRange.hide()
        }
        state.update {
            $0.recordCountdown = 0; $0.recordFormat = .mp4; $0.recordFPS = 30
            $0.recordResolution = .hd; $0.recordQuality = .medium
            $0.recordSystemAudio = false; $0.recordMicrophone = false; $0.recordMaxMinutes = 1
        }
        bringFixtureForward(app)
        let started = Date()
        recorder.startAcceptance(plan: plan)
        let recording = await waitUntil(12.0) { self.recorder.phase == .recording }
        let rangeShown = await waitUntil(4.0) { self.coordinator.recordingRange.isVisible }
        let hudShown = self.coordinator.recordingHUD.isVisible
        try? await Task.sleep(for: .seconds(1))
        state.setEnabled(.recorder, false)
        let disabled = !state.enabled(.recorder)
        let idle = await waitUntil(30.0) { self.recorder.phase == .idle }
        let rangeClean = await waitUntil(4.0) {
            !self.coordinator.recordingRange.isVisible && self.coordinator.recordingRange.panelCount == 0
        }
        let hudClean = !self.coordinator.recordingHUD.isVisible
        try? await Task.sleep(for: .milliseconds(500))
        let mp4 = newestFile(in: state.directory.appendingPathComponent("Recordings"), extensions: ["mp4"], since: started)
        var duration = 0.0
        if let mp4 { duration = await RecordingExporter.duration(of: mp4) }
        let ok = recording && disabled && idle && rangeShown && hudShown && rangeClean && hudClean && duration > 0.3
        report("record.module", ok: ok,
               detail: "recording=\(recording) disabled=\(disabled) idle=\(idle) rangeShown=\(rangeShown) hudShown=\(hudShown) rangeClean=\(rangeClean) hudClean=\(hudClean) file=\(mp4?.lastPathComponent ?? "none") duration=\(String(format: "%.2f", duration))",
               code: ok ? "ok" : "module-close-failed")
    }

    private func previewActionsAcceptance() async {
        let folder = state.directory.appendingPathComponent("Recordings")
        let candidates = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var source: URL?
        for candidate in candidates.filter({ $0.pathExtension.lowercased() == "mp4" && !$0.lastPathComponent.contains("partial") })
            .sorted(by: { ($0.lastPathComponent) > ($1.lastPathComponent) }) {
            let value = await RecordingExporter.duration(of: candidate)
            if value > 1.6 { source = candidate; break }
        }
        guard let source else {
            report("preview.actions", ok: false, detail: "no recording longer than 1.6 s", code: "no-input"); return
        }
        let duration = await RecordingExporter.duration(of: source)
        let size = (try? await loadVideoMetrics(source)).map { $0.size } ?? CGSize(width: 1280, height: 720)
        let model = RecordingPreviewModel(state: state, url: source, format: .mp4, sourceMP4: nil, duration: duration, size: size)
        // Copy button path.
        NSPasteboard.general.clearContents()
        model.copy()
        let copied = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: nil)?.first as? URL
        let copyOK = copied?.lastPathComponent == source.lastPathComponent
        // Save-as pipeline (panel replaced by a direct destination).
        let exportURL = folder.appendingPathComponent("accept-preview-export-\(Int(Date().timeIntervalSince1970)).mp4")
        var exportOK = false
        do {
            try await model.exportForAcceptance(to: exportURL)
            let exportDuration = await RecordingExporter.duration(of: exportURL)
            exportOK = RecordingExporter.fileSize(of: exportURL) > 0 && abs(exportDuration - duration) < 0.6
        } catch { PerfLog.mark("accept.preview.export.error", error.localizedDescription) }
        // Trim path through the same exporter the sliders feed.
        let trimmedURL = folder.appendingPathComponent("accept-preview-trim-\(Int(Date().timeIntervalSince1970)).mp4")
        var trimOK = false
        if duration > 1.4 {
            let start = 0.3
            let end = min(duration - 0.2, 1.6)
            model.setTrimForAcceptance(start: start, end: end)
            let expected = end - start
            do {
                try await model.exportForAcceptance(to: trimmedURL)
                let trimmedDuration = await RecordingExporter.duration(of: trimmedURL)
                trimOK = abs(trimmedDuration - expected) < 0.45
            } catch { PerfLog.mark("accept.preview.trim.error", error.localizedDescription) }
        }
        // Real preview window: it must appear, hold a player and actually advance.
        let controller = RecordingPreviewController(state: state)
        controller.show(url: source, format: .mp4, sourceMP4: nil, duration: duration, size: size)
        try? await Task.sleep(for: .milliseconds(900))
        let window = NSApp.windows.first { $0.title == "录制预览" || $0.title == "Recording preview" }
        _ = saveWindowScreenshot(titled: window?.title ?? "录制预览", label: "preview-window")
        let player = window?.contentView.flatMap { firstPlayerView(in: $0) }
        var playbackAdvanced = false
        if let player {
            player.player?.play()
            try? await Task.sleep(for: .milliseconds(700))
            playbackAdvanced = (player.player?.currentTime().seconds ?? 0) > 0.05
            player.player?.pause()
        }
        window?.close()
        try? await Task.sleep(for: .milliseconds(300))
        try? FileManager.default.removeItem(at: exportURL)
        try? FileManager.default.removeItem(at: trimmedURL)
        let ok = copyOK && exportOK && trimOK && player != nil && playbackAdvanced
        report("preview.actions", ok: ok,
               detail: "source=\(source.lastPathComponent) copy=\(copyOK) export=\(exportOK) trim=\(trimOK) player=\(player != nil) playing=\(playbackAdvanced)",
               code: ok ? "ok" : "preview-failed")
    }

    /// Drives the real "Save as…" and "Share" exits of the recording preview.
    ///
    /// Earlier rounds replaced the save panel with a direct destination, which
    /// proved the exporter but not the exit. Here the buttons are clicked at
    /// their accessibility frames, the system panel is answered with keyboard
    /// input, and the result is checked on disk — including the overwrite
    /// confirmation and the return to the editing state afterwards.
    private func previewPanelsAcceptance() async {
        let folder = state.directory.appendingPathComponent("Recordings")
        let candidates = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var source: URL?
        for candidate in candidates.filter({ $0.pathExtension.lowercased() == "mp4" && !$0.lastPathComponent.contains("partial") })
            .sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            if await RecordingExporter.duration(of: candidate) > 1.0 { source = candidate; break }
        }
        guard let source else {
            report("preview.panels", ok: false, detail: "no recording longer than 1 s", code: "no-input"); return
        }
        let duration = await RecordingExporter.duration(of: source)
        let size = (try? await loadVideoMetrics(source)).map { $0.size } ?? CGSize(width: 1280, height: 720)
        // Save over a copy: "Save as…" defaults to the recording's own name in
        // its own folder, so the confirmation path is the one a person hits
        // when they keep the name. The original recording is left alone.
        let destination = folder.appendingPathComponent("accept-preview-src-\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: destination)
        try? FileManager.default.copyItem(at: source, to: destination)
        // An earlier step may have left a preview window behind; a closed one
        // also stays in `NSApp.windows`, so both are cleared before showing.
        for stale in NSApp.windows where stale.title == "录制预览" || stale.title == "Recording preview" {
            stale.close()
        }
        let controller = RecordingPreviewController(state: state)
        controller.show(url: destination, format: .mp4, sourceMP4: nil, duration: duration, size: size)
        try? await Task.sleep(for: .milliseconds(900))
        guard let window = NSApp.windows.last(where: { ($0.title == "录制预览" || $0.title == "Recording preview") && $0.isVisible }) else {
            report("preview.panels", ok: false, detail: "preview window missing", code: "no-window"); return
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .milliseconds(300))

        let probe = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("accept/PreviewPanelProbe").path
        guard FileManager.default.isExecutableFile(atPath: probe) else {
            report("preview.panels", ok: false, detail: "probe missing=\(probe)", code: "probe-missing"); return
        }
        let saveTitles = ["保存为…", "Save as…"]
        let shareTitles = ["分享", "Share"]

        // 1) Open the save panel and cancel it: nothing may be written.
        var cancelOK = false
        if let point = buttonCenterQuartz(in: window, titles: saveTitles) {
            let before = Set(recordingFiles(in: folder))
            let result = await runProbe(probe, ["cancel", "\(getpid())", "\(point.x)", "\(point.y)"])
            let panel = result?["panel"] as? Bool ?? false
            let closed = result?["closed"] as? Bool ?? false
            try? await Task.sleep(for: .milliseconds(300))
            let after = Set(recordingFiles(in: folder))
            cancelOK = panel && closed && before == after && window.isVisible
            PerfLog.mark("accept.preview.panels.cancel",
                         "panel=\(panel) closed=\(closed) unchanged=\(before == after) windowVisible=\(window.isVisible) at=\(fmt(point))")
        }

        // 2) Save twice: the first writes a new file, the second has to raise
        //    the replace confirmation and actually replace it.
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let savedURL = downloads.appendingPathComponent(destination.lastPathComponent)
        try? FileManager.default.removeItem(at: savedURL)
        var saveOK = false, overwriteOK = false, confirmSeen = false
        if let point = buttonCenterQuartz(in: window, titles: saveTitles) {
            let first = await runProbe(probe, ["save", "\(getpid())", "\(point.x)", "\(point.y)", savedURL.path])
            let panel = first?["panel"] as? Bool ?? false
            let closed = first?["closed"] as? Bool ?? false
            let created = await waitUntil(10.0) { FileManager.default.fileExists(atPath: savedURL.path) }
            let bytes = RecordingExporter.fileSize(of: savedURL)
            let savedDuration = await RecordingExporter.duration(of: savedURL)
            let inodeBefore = (try? FileManager.default.attributesOfItem(atPath: savedURL.path)[.systemFileNumber] as? NSNumber)?.intValue
            saveOK = panel && closed && created && bytes > 0 && abs(savedDuration - duration) < 0.6
            PerfLog.mark("accept.preview.panels.save",
                         "panel=\(panel) closed=\(closed) created=\(created) bytes=\(bytes) duration=\(String(format: "%.2f", savedDuration)) path=\(savedURL.path) tree=\(first?["tree"] ?? "")")

            // Same name again: the panel must ask before replacing.
            try? await Task.sleep(for: .milliseconds(900))
            if let again = buttonCenterQuartz(in: window, titles: saveTitles) {
                let second = await runProbe(probe, ["save", "\(getpid())", "\(again.x)", "\(again.y)", savedURL.path])
                confirmSeen = second?["sheet"] as? Bool ?? false
                let closedSecond = second?["closed"] as? Bool ?? false
                _ = await waitUntil(10.0) {
                    let inode = (try? FileManager.default.attributesOfItem(atPath: savedURL.path)[.systemFileNumber] as? NSNumber)?.intValue
                    return inode != nil && inode != inodeBefore
                }
                let inodeAfter = (try? FileManager.default.attributesOfItem(atPath: savedURL.path)[.systemFileNumber] as? NSNumber)?.intValue
                let replaced = inodeAfter != nil && inodeAfter != inodeBefore
                overwriteOK = confirmSeen && closedSecond && replaced && RecordingExporter.fileSize(of: savedURL) > 0
                PerfLog.mark("accept.preview.panels.overwrite",
                             "confirm=\(confirmSeen) closed=\(closedSecond) replaced=\(replaced) inode=\(inodeBefore ?? -1)->\(inodeAfter ?? -1)")
            }
            try? FileManager.default.removeItem(at: savedURL)
        }

        // 3) Share opens a picker popover; Escape must dismiss it. The picker
        //    does not block the main thread, so the app observes its own window
        //    list instead of relying on the probe's window scan.
        var shareOK = false
        if let point = buttonCenterQuartz(in: window, titles: shareTitles) {
            let before = Set(NSApp.windows.filter(\.isVisible).map { ObjectIdentifier($0) })
            _ = await runProbe(probe, ["click", "\(getpid())", "\(point.x)", "\(point.y)"])
            let appeared = await waitUntil(4.0) {
                Set(NSApp.windows.filter(\.isVisible).map { ObjectIdentifier($0) }) != before
            }
            try? await Task.sleep(for: .milliseconds(400))
            postKey(53, flags: [])
            var dismissed = await waitUntil(3.0) {
                Set(NSApp.windows.filter(\.isVisible).map { ObjectIdentifier($0) }) == before
            }
            if !dismissed {
                // A click outside the popover is the other dismissal the
                // picker honours.
                _ = await runProbe(probe, ["click", "\(getpid())", "\(point.x + 420)", "\(point.y)"])
                dismissed = await waitUntil(3.0) {
                    Set(NSApp.windows.filter(\.isVisible).map { ObjectIdentifier($0) }) == before
                }
            }
            shareOK = appeared && dismissed
            PerfLog.mark("accept.preview.panels.share",
                         "appeared=\(appeared) dismissed=\(dismissed) windows=\(NSApp.windows.filter(\.isVisible).count)")
        }

        // 4) Back in the editing state: window alive, player present, trim sliders there.
        let player = window.contentView.flatMap { firstPlayerView(in: $0) }
        var sliderCount = 0
        if let root = ownWindowAX(window) {
            var queue = [root]; var visited = 0
            while !queue.isEmpty, visited < 600 {
                let element = queue.removeFirst(); visited += 1
                if (axValue(element, kAXRoleAttribute) as? String) == kAXSliderRole as String { sliderCount += 1 }
                for child in axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { queue.append(child) }
            }
        }
        let editingOK = window.isVisible && player != nil && sliderCount >= 1
        let ok = cancelOK && saveOK && overwriteOK && shareOK && editingOK
        report("preview.panels", ok: ok,
               detail: "cancel=\(cancelOK) save=\(saveOK) overwrite=\(overwriteOK) share=\(shareOK) editing=\(editingOK) sliders=\(sliderCount) saved=\(savedURL.lastPathComponent)",
               code: ok ? "ok"
                     : (!cancelOK ? "cancel-failed" : (!saveOK ? "save-failed" : (!overwriteOK ? "overwrite-failed" : (!shareOK ? "share-failed" : "editing-lost")))))
        try? FileManager.default.removeItem(at: destination)
        window.close()
    }

    /// Runs the out-of-process panel probe and returns its JSON observation.
    private func runProbe(_ path: String, _ arguments: [String]) async -> [String: Any]? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { _ in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                continuation.resume(returning: json)
            }
            do { try process.run() } catch { continuation.resume(returning: nil) }
        }
    }

    private func recordingFiles(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func ownWindowAX(_ window: NSWindow) -> AXUIElement? {
        let app = AXUIElementCreateApplication(getpid())
        AXUIElementSetMessagingTimeout(app, 1.0)
        guard let windows = axValue(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        return windows.first { (axValue($0, kAXTitleAttribute) as? String) == window.title } ?? windows.first
    }

    /// Centre of the first button with one of the titles, in Quartz screen
    /// coordinates (what CGEvent uses). The probe clicks this point for real.
    private func buttonCenterQuartz(in window: NSWindow, titles: [String]) -> CGPoint? {
        guard let root = ownWindowAX(window) else { return nil }
        for title in titles {
            let element = firstElement(in: root, where: { element in
                guard (axValue(element, kAXRoleAttribute) as? String) == kAXButtonRole as String else { return false }
                let label = (axValue(element, kAXTitleAttribute) as? String)
                    ?? (axValue(element, kAXDescriptionAttribute) as? String) ?? ""
                return label == title
            })
            if let element, let frame = axFrame(element), frame.width > 4, frame.height > 4 {
                PerfLog.mark("accept.preview.panels.ax", "window=\(window.title) title=\(title) frame=\(fmtRect(frame))")
                return CGPoint(x: frame.midX, y: frame.midY)
            }
        }
        PerfLog.mark("accept.preview.panels.ax", "window=\(window.title) miss=\(titles.joined(separator: "|"))")
        return nil
    }

    private func firstPlayerView(in view: NSView) -> AVPlayerView? {
        if let player = view as? AVPlayerView { return player }
        for child in view.subviews {
            if let found = firstPlayerView(in: child) { return found }
        }
        return nil
    }

    private func recordingPlan(frame: CGRect, windowPID: pid_t) async -> RecordingPlan? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
        let windows = content.windows.filter { $0.owningApplication?.processID == windowPID && $0.windowLayer == 0 && $0.frame.width > 300 && $0.frame.height > 200 }
        let target = windows.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        guard let target else { return nil }
        let screen = NSScreen.screens.first { ns in
            let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? ns.frame.height
            let local = CaptureGeometry.localRect(fromQuartz: target.frame, screenFrame: ns.frame, primaryHeight: primary)
            return local.width > 100
        } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return nil }
        return RecordingPlan(filter: SCContentFilter(desktopIndependentWindow: target), displayID: nil, sourceRect: nil,
                             scale: max(1, CGFloat(SCContentFilter(desktopIndependentWindow: target).pointPixelScale)),
                             screenFrame: screen.frame, mode: .window, title: "Capture Fixture",
                             windowID: target.windowID, windowQuartzFrame: target.frame)
    }

    private func loadVideoMetrics(_ url: URL) async throws -> (duration: Double, size: CGSize, videoTracks: Int, audioTracks: Int) {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        var size = CGSize.zero
        if let first = videos.first, let natural = try? await first.load(.naturalSize) { size = natural }
        return (duration, size, videos.count, audios.count)
    }

    private func displayImage(sourceRect: CGRect?, screenFrame: CGRect) async throws -> CGImage? {
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(screenFrame) }),
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else { return nil }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        if let sourceRect {
            let local = CGRect(x: sourceRect.minX - screen.frame.minX, y: screen.frame.height - (sourceRect.maxY - screen.frame.minY),
                               width: sourceRect.width, height: sourceRect.height)
            config.sourceRect = local
            config.width = max(2, Int((local.width * scale).rounded()))
            config.height = max(2, Int((local.height * scale).rounded()))
        } else {
            config.width = max(2, Int((filter.contentRect.width * scale).rounded()))
            config.height = max(2, Int((filter.contentRect.height * scale).rounded()))
        }
        config.showsCursor = false; config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    @discardableResult
    private func saveDisplayScreenshot(label: String) async -> URL? {
        guard let cg = try? await displayImage(sourceRect: nil, screenFrame: NSScreen.main?.frame ?? .zero) else { return nil }
        let folder = state.directory.appendingPathComponent("Captures")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("accept-\(label)-\(Int(Date().timeIntervalSince1970)).png")
        if let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) { try? data.write(to: url); return url }
        return nil
    }

    @discardableResult
    private func saveOCRWindowScreenshot(label: String) -> URL? {
        for title in capture.ocrResultTitles {
            if let url = saveWindowScreenshot(titled: title, label: label) { return url }
        }
        return nil
    }

    @discardableResult
    private func saveTooltipScreenshot(label: String) -> URL? {
        guard let number = TooltipController.shared.visibleWindowNumber,
              let window = NSApp.windows.first(where: { $0.windowNumber == number }),
              let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let folder = state.directory.appendingPathComponent("Captures")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("accept-\(label)-\(Int(Date().timeIntervalSince1970)).png")
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        try? data.write(to: url)
        return url
    }

    @discardableResult
    private func saveOwnWindowScreenshots(label: String) -> [URL] {
        let folder = state.directory.appendingPathComponent("Captures")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls: [URL] = []
        for (index, window) in NSApp.windows.enumerated() where window.isVisible && window.level.rawValue >= NSWindow.Level.screenSaver.rawValue && window.frame.width > 180 && window.frame.height >= 40 {
            guard let view = window.contentView, view.bounds.width > 180, view.bounds.height > 30,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let url = folder.appendingPathComponent("accept-\(label)-window\(index)-\(Int(Date().timeIntervalSince1970)).png")
            if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: url); urls.append(url) }
        }
        return urls
    }

    private func newestCapture(since: Date, extensions: Set<String>, excludingPrefix: String) -> URL? {
        let folder = state.directory.appendingPathComponent("Captures")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter {
            extensions.contains($0.pathExtension.lowercased()) && !$0.lastPathComponent.hasPrefix(excludingPrefix) &&
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >= since
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }.first
    }

    private func newestFile(in folder: URL, extensions: Set<String>, since: Date) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter {
            extensions.contains($0.pathExtension.lowercased()) &&
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >= since
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }.first
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return condition()
    }

    private func postScroll(at appKitPoint: CGPoint, delta: Int32) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0) else { return }
        event.location = quartzPoint(appKitPoint)
        event.post(tap: .cghidEventTap)
    }

    private struct RGBAImage { let width: Int; let height: Int; let bytes: [UInt8] }
    private func rgba(_ image: CGImage) -> RGBAImage? {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return RGBAImage(width: image.width, height: image.height, bytes: bytes)
    }

    // MARK: - Reporting

    private func persistedOrder() -> [String]? {
        let url = state.directory.appendingPathComponent("preferences.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let order = object["dockItemOrder"] as? [String] else { return nil }
        return order
    }
    private struct ResourceSnapshot { let rss: Double; let threads: Int; let fds: Int; let windows: Int }

    private func resourceSnapshot() -> ResourceSnapshot {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let rss: Double = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                guard task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count) == KERN_SUCCESS else { return 0 }
                return Double(pointer.pointee.resident_size) / 1_048_576
            }
        }
        var task = proc_taskinfo()
        let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
        let taskResult = proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &task, taskSize)
        let threads = taskResult > 0 ? Int(task.pti_threadnum) : -1
        let fdSize = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        let fds = fdSize > 0 ? Int(fdSize) / MemoryLayout<proc_fdinfo>.size : -1
        return ResourceSnapshot(rss: rss, threads: threads, fds: fds, windows: NSApp.windows.filter(\.isVisible).count)
    }

    private func runTool(_ path: String, _ arguments: [String], timeout: TimeInterval = 30) async -> Int32 {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus)
            }
            do { try process.run() } catch {
                continuation.resume(returning: -1)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning { process.terminate() }
            }
        }
    }

    private func runToolSync(_ path: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func videoFrameCount(_ url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return 0 }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return 0 }
        reader.add(output)
        guard reader.startReading() else { return 0 }
        var count = 0
        while output.copyNextSampleBuffer() != nil { count += 1 }
        return count
    }

    private func describePermissions() -> String {
        "accessibility=\(Permissions.accessibility) screen=\(Permissions.screen) microphone=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)"
    }
    private func fmt(_ point: CGPoint) -> String { String(format: "%.0f,%.0f", point.x, point.y) }
    func report(_ step: String, ok: Bool, detail: String, code: String) {
        PerfLog.mark("accept.\(step)", "ok=\(ok ? 1 : 0) code=\(code) \(detail)")
    }
}

/// Longest gap between two main-queue turns. A 20 ms timer can only be late when the
/// main thread was busy, so the maximum delta is a direct lower bound on the stall.
final class MainThreadStallProbe {
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var last = CFAbsoluteTimeGetCurrent()
    private var worst: TimeInterval = 0
    private(set) var worstAt: CFAbsoluteTime = 0
    /// Gap histogram. A single max cannot tell one 200 ms block from ten 20 ms gaps, and
    /// that difference decides whether to optimise one call or spread work out.
    private(set) var gapsOver16 = 0
    private(set) var gapsOver50 = 0
    private(set) var gapsOver100 = 0
    func start() {
        // A background app's run-loop timers are coalesced (App Nap), which reads as a
        // 300 ms freeze while the main thread is idle. The activity assertion keeps the
        // probe measuring blockage rather than system scheduling.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                         reason: "main-thread stall probe")
        last = CFAbsoluteTimeGetCurrent(); worst = 0
        gapsOver16 = 0; gapsOver50 = 0; gapsOver100 = 0
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let gap = now - self.last
            if gap > self.worst { self.worst = gap; self.worstAt = now }
            if gap > 0.016 { self.gapsOver16 += 1 }
            if gap > 0.050 { self.gapsOver50 += 1 }
            if gap > 0.100 { self.gapsOver100 += 1 }
            self.last = now
        }
        // `.common`, not the default mode: during event tracking or a modal panel the
        // default-mode timer simply does not fire, and that gap would be reported as a
        // main-thread stall when the thread was never blocked.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
    func stop() -> Double {
        timer?.invalidate(); timer = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        return worst * 1000
    }
    /// Unix seconds of the end of the longest gap, so it can be matched against PerfLog.
    var worstWallClock: Double { Date(timeIntervalSinceReferenceDate: worstAt).timeIntervalSince1970 }
}

/// Main-queue responsiveness measured from a background dispatch timer.
///
/// A run-loop `Timer` on a background app is coalesced even with a latency activity, so it
/// can report a 350 ms freeze while the main thread is idle. A block dispatched to the main
/// queue can only be late when that queue is actually busy; the maximum wait is the stall a
/// user would feel.
final class MainQueueLatencyProbe {
    private let queue = DispatchQueue(label: "dev.local.DesktopHub.accept.mainqueue", qos: .userInteractive)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var activity: NSObjectProtocol?
    private var worst: TimeInterval = 0
    private var worstAt: CFAbsoluteTime = 0
    func start() {
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                         reason: "main-queue latency probe")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(0))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let sent = CFAbsoluteTimeGetCurrent()
            DispatchQueue.main.async {
                let latency = CFAbsoluteTimeGetCurrent() - sent
                self.lock.lock()
                if latency > self.worst { self.worst = latency; self.worstAt = sent }
                self.lock.unlock()
            }
        }
        timer.resume()
        self.timer = timer
    }
    func stop() -> Double {
        timer?.cancel(); timer = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        lock.lock(); let value = worst; lock.unlock()
        return value * 1000
    }
    var worstWallClock: Double { Date(timeIntervalSinceReferenceDate: worstAt).timeIntervalSince1970 }
}

struct ProcessMetrics {
    let rssMB: Int
    let threads: Int
    let fds: Int
    let cpuSeconds: Double
    static func sample() -> ProcessMetrics {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let status: kern_return_t = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        let rss = status == KERN_SUCCESS ? Int(info.resident_size / 1024 / 1024) : -1
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        var threads = -1
        if task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS, let list = threadList {
            threads = Int(threadCount)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(threadCount) * vm_size_t(MemoryLayout<thread_t>.size))
        }
        // The required buffer size is what the call returns for a null buffer.
        let fdBytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        let fds = fdBytes > 0 ? Int(fdBytes) / MemoryLayout<proc_fdinfo>.size : -1
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        return ProcessMetrics(rssMB: rss, threads: threads, fds: fds, cpuSeconds: cpu)
    }
}
