import AppKit
import ApplicationServices
import ScreenCaptureKit
import HubCore

/// Acceptance for the workbench / focus-mode recovery work.
///
/// Everything here runs against fixture applications and (when the run is started with
/// `DESKTOPHUB_DATA_DIR`) a throwaway support folder, so a failing step cannot modify the
/// person's own workbenches, preferences or hidden applications. The one exception is the
/// two crash steps, which kill this process on purpose: they are driven by a driver script
/// that starts the app twice.
@MainActor
extension AcceptanceRunner {
    // MARK: - Fixtures

    private func fixtureBundle(_ suffix: String) -> String {
        "dev.local.DesktopHub.SwitcherFixture" + suffix
    }
    private func fixtureURL(_ suffix: String) -> URL {
        Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("accept/SwitcherFixture\(suffix).app")
    }

    /// Replaces any running instance so the window set is exactly what was asked for.
    /// Replaces the running instance and proves the replacement really started with the
    /// arguments it was given.
    ///
    /// `openApplication` silently activates an existing instance instead of launching a
    /// new one, and LaunchServices drops the arguments in that case. A step that asked for
    /// a non-resizable window then tested an ordinary one and reported a failure that did
    /// not exist. The fixture writes its arguments to a per-bundle file so the caller can
    /// check what is actually running.
    @discardableResult
    func launchFixture(_ suffix: String, _ arguments: [String]) async -> Bool {
        let bundle = fixtureBundle(suffix)
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) { app.terminate() }
        let deadline = Date().addingTimeInterval(10)
        while !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(150))
        }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) { app.forceTerminate() }
            try? await Task.sleep(for: .milliseconds(500))
        }
        let url = fixtureURL(suffix)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        try? FileManager.default.removeItem(at: argumentFile(suffix))
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.arguments = arguments
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        // Wait for the new process *and* for its windows.
        let launchDeadline = Date().addingTimeInterval(8)
        while Date() < launchDeadline {
            try? await Task.sleep(for: .milliseconds(200))
            if !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty { break }
        }
        try? await Task.sleep(for: .milliseconds(900))
        await windows.refresh()
        let recorded = (try? String(contentsOf: argumentFile(suffix), encoding: .utf8)) ?? ""
        let missing = arguments.filter { !recorded.contains($0) }
        if !missing.isEmpty {
            PerfLog.mark("accept.fixture.mismatch", "bundle=\(bundle) missing=\(missing.joined(separator: "+")) running=\(recorded)")
            return false
        }
        return true
    }
    private func argumentFile(_ suffix: String) -> URL {
        URL(fileURLWithPath: "/tmp/switcher-fixture-args-\(suffix.isEmpty ? "A" : suffix).txt")
    }
    /// The workbench arranges on the display under the pointer. An automated run must not
    /// depend on where the person left the pointer, and moving windows across displays is
    /// both slow and hard to assert.
    func useMainDisplay() {
        guard let main = NSScreen.screens.first else { return }
        CGWarpMouseCursorPosition(CGPoint(x: main.frame.midX, y: main.frame.height * 0.55))
        CGAssociateMouseAndMouseCursorPosition(1)
        PerfLog.mark("accept.pointer", "display=\(main.localizedName)")
    }

    func terminateFixture(_ suffix: String) {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: fixtureBundle(suffix)) { app.terminate() }
    }

    private func windowsOf(_ suffix: String, title: String? = nil,
                           includingHidden: Bool = true) -> [HubWindow] {
        windows.filtered(respectVisibilityFilters: false)
            .filter { $0.bundleID == fixtureBundle(suffix) }
            .filter { title == nil || $0.title == title }
    }

    private func frame(_ id: String) -> CGRect? {
        windows.filtered(respectVisibilityFilters: false).first { $0.id == id }
            .map { windows.frameInQuartz($0) }
    }

    /// The window server's frame, independent of the application's Accessibility queue.
    ///
    /// `frame(id)` falls back to the last enumerated frame when the app is frozen, which is
    /// the right thing for display but cannot show whether a queued AX write landed after
    /// the app woke up. The window-server bounds are live in both states.
    private func windowServerFrame(_ id: String) -> CGRect? {
        guard let window = windows.filtered(respectVisibilityFilters: false).first(where: { $0.id == id }),
              let windowID = window.windowID,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let bounds = list.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// Reads a window directly from the window server. The CGWindowID is owned by the
    /// target application, so it survives a relaunch of DesktopHub even when the frozen
    /// app cannot answer Accessibility and therefore has no `HubWindow` row.
    private func windowServerFrame(windowID: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let bounds = list.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    private func windowServerFrame(pid: pid_t, near expected: CGRect?) -> CGRect? {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var best: (frame: CGRect, distance: CGFloat)?
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
            let score = expected.map { distance(frame, $0) } ?? 0
            if best == nil || score < best!.distance { best = (frame, score) }
        }
        return best?.frame
    }

    /// The window-server frame of a member after the app restarted. The stored runtime
    /// identity is normally still valid; when it is not, pick the fixture window nearest
    /// the recorded grid frame instead of reporting a false "not arranged".
    private func frozenWindowServerFrame(id: String, bundle: String, near grid: CGRect?) -> CGRect? {
        if let frame = windowServerFrame(id) { return frame }
        var best: (frame: CGRect, distance: CGFloat)?
        for window in windowsOf(bundle) {
            guard let frame = windowServerFrame(window.id) else { continue }
            let score = grid.map { distance(frame, $0) } ?? 0
            if best == nil || score < best!.distance { best = (frame, score) }
        }
        return best?.frame
    }

    /// Waits until two consecutive reads agree. Window-server resizes are animated, so a
    /// single sample after a fixed sleep is what made the previous round report a correct
    /// restore as a failure.
    private func settle(_ ids: [String], timeout: Double = 12) async -> [String: CGRect] {
        var previous: [String: CGRect] = [:]
        var stableCount = 0
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            // The old loop called `frameInQuartz` for every id on the main thread. With a
            // frozen fixture that put a 200 ms AX timeout inside the very measurements this
            // helper supports, and the probe then reported the harness's own stall as the
            // product's. Read the batch off-main instead.
            let targets = ids.compactMap { id in
                windows.filtered(respectVisibilityFilters: false).first { $0.id == id }
            }
            let current = targets.isEmpty ? [:] : await windows.liveFrames(targets, timeout: 0.6)
            if current == previous, current.count == ids.count {
                stableCount += 1
                if stableCount >= 2 { return current }
            } else {
                stableCount = 0
            }
            previous = current
            try? await Task.sleep(for: .milliseconds(180))
        }
        return previous
    }

    /// "Active" only means the session record exists; the grid may still be applying.
    private func waitForArrangement(timeout: Double = 30) async {
        let service = coordinator.workbenches
        let deadline = Date().addingTimeInterval(timeout)
        // `arranging` is set in the same turn as `state = .active`, and only after the
        // window list came back; waiting for the flag alone returned immediately because
        // the enter task had not started yet.
        while Date() < deadline {
            if service.state == .active, !service.arranging { return }
            if service.state == .idle || service.state == .failed { return }
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    /// Waits for the service to settle into a state where nothing is in flight.
    private func waitForIdle(timeout: Double = 30) async {
        let service = coordinator.workbenches
        let deadline = Date().addingTimeInterval(timeout)
        while service.state != .idle && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    private func describe(_ frames: [String: CGRect]) -> String {
        frames.keys.sorted().map { key in
            let value = frames[key] ?? .zero
            return "\(key.suffix(6))=\(Int(value.minX)),\(Int(value.minY)),\(Int(value.width))x\(Int(value.height))"
        }.joined(separator: "|")
    }

    private func distance(_ a: CGRect?, _ b: CGRect?) -> CGFloat {
        guard let a, let b else { return .greatestFiniteMagnitude }
        return max(abs(a.minX - b.minX), max(abs(a.minY - b.minY),
                   max(abs(a.width - b.width), abs(a.height - b.height))))
    }

    @discardableResult
    private func moveViaAX(_ id: String, to rect: CGRect) async -> Bool {
        guard let window = windows.filtered(respectVisibilityFilters: false).first(where: { $0.id == id }) else { return false }
        AXUIElementSetMessagingTimeout(window.element, 0.3)
        var size = rect.size, origin = rect.origin
        var ok = true
        if let value = AXValueCreate(.cgSize, &size) {
            ok = AXUIElementSetAttributeValue(window.element, kAXSizeAttribute as CFString, value) == .success
        }
        try? await Task.sleep(for: .milliseconds(250))
        if let value = AXValueCreate(.cgPoint, &origin) {
            ok = AXUIElementSetAttributeValue(window.element, kAXPositionAttribute as CFString, value) == .success && ok
        }
        try? await Task.sleep(for: .milliseconds(250))
        return ok
    }

    // MARK: - Identity and put-back

    /// Two windows with the same title: separate members, separate identities, an
    /// enumeration-order change in the middle, and one window put back on its own.
    func workbenchIdentity() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("wbid", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "4", "--same-title", "2"]) else {
            report("wbid", ok: false, detail: "fixture missing", code: "skipped"); return
        }
        let same = windowsOf("", title: "Same Title")
        guard same.count == 2 else {
            report("wbid", ok: false, detail: "expected two same-title windows, found \(same.count)", code: "skipped"); return
        }
        let ids = same.map(\.id)
        let before = await settle(ids)
        let service = coordinator.workbenches
        guard let workbench = service.create(name: "accept-identity-\(Int(Date().timeIntervalSince1970))", from: same) else {
            report("wbid", ok: false, detail: "create failed", code: "failed"); return
        }
        let distinct = Set(workbench.members.map(\.id)).count == 2 && workbench.members.count == 2

        service.enter(workbench.id)
        await waitForArrangement()
        let arranged = await settle(ids)
        let moved = ids.contains { distance(before[$0], arranged[$0]) > 8 }
        // Force a different enumeration order before the put-back: the second window is
        // raised, so any code that still worked by position would act on the wrong one.
        if let second = same.last {
            AXUIElementPerformAction(second.element, kAXRaiseAction as CFString)
            try? await Task.sleep(for: .milliseconds(600))
            await windows.refresh()
        }
        let first = workbench.members[0]
        service.putBack(first, from: workbench.id)
        await waitForArrangement()
        let afterPutBack = await settle(ids)
        let putBackHit = ids.first { distance(afterPutBack[$0], before[$0]) < 4 }
        let identityCorrect = putBackHit != nil && first.windowIdentity == putBackHit
        let otherStayed = ids.filter { $0 != putBackHit }.allSatisfy { distance(afterPutBack[$0], arranged[$0]) < 12 }

        service.leave()
        await waitForIdle()
        let restored = await settle(ids)
        let allBack = ids.allSatisfy { distance(restored[$0], before[$0]) < 5 }
        // Nothing may touch the windows after the session ended.
        try? await Task.sleep(for: .milliseconds(2200))
        let later = await settle(ids, timeout: 3)
        let quiet = ids.allSatisfy { distance(later[$0], restored[$0]) < 3 }
        let recordGone = !FileManager.default.fileExists(atPath: state.directory.appendingPathComponent("workbench-state.json").path)
        service.remove(workbench.id)
        report("wbid", ok: distinct && moved && identityCorrect && otherStayed && allBack && quiet && recordGone,
               detail: "members=\(workbench.members.count) distinct=\(distinct) moved=\(moved) putBackHit=\(identityCorrect) otherStayed=\(otherStayed) allBack=\(allBack) quiet=\(quiet) recordGone=\(recordGone) before=\(describe(before)) arranged=\(describe(arranged)) restored=\(describe(restored))",
               code: !distinct ? "members-merged" : (!moved ? "not-arranged" : (!identityCorrect ? "wrong-window-put-back" : (allBack && quiet && recordGone ? "ok" : "restore-unstable"))) )
    }

    /// Ground truth for "the window will not take the size we send".
    ///
    /// The workbench log shows `sizeWrites=2` accepted, yet the height stops at 533/573
    /// instead of 833. This asks the window server directly, one attribute at a time, and
    /// records the AX error and the frame after each write — so the next fix is based on
    /// what the API does, not on what we assume it does.
    func axSizeProbe() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("axprobe", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "2"]) else {
            report("axprobe", ok: false, detail: "fixture missing", code: "fixture"); return
        }
        guard let window = windowsOf("").first else {
            report("axprobe", ok: false, detail: "no fixture window", code: "skipped"); return
        }
        let element = window.element
        AXUIElementSetMessagingTimeout(element, 0.3)
        var log: [String] = []
        func describe(_ value: CGRect?) -> String {
            guard let value else { return "nil" }
            return "\(Int(value.minX)),\(Int(value.minY)),\(Int(value.width))x\(Int(value.height))"
        }
        log.append("start=\(describe(axFrame(element)))")
        // Screen geometry, to separate "the API refused" from "the window does not fit".
        let screen = NSScreen.screens.first?.visibleFrame ?? .zero
        log.append("visible=\(describe(screen))")
        for size in [CGSize(width: 839, height: 833), CGSize(width: 839, height: 600), CGSize(width: 700, height: 400)] {
            var value = size
            let attribute = AXValueCreate(.cgSize, &value)
            let code = attribute.map { AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, $0) } ?? .illegalArgument
            try? await Task.sleep(for: .milliseconds(400))
            log.append("setSize=\(Int(size.width))x\(Int(size.height)) code=\(code.rawValue) now=\(describe(axFrame(element)))")
        }
        for origin in [CGPoint(x: 965, y: 109), CGPoint(x: 300, y: 300)] {
            var value = origin
            let attribute = AXValueCreate(.cgPoint, &value)
            let code = attribute.map { AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, $0) } ?? .illegalArgument
            try? await Task.sleep(for: .milliseconds(400))
            log.append("setPos=\(Int(origin.x)),\(Int(origin.y)) code=\(code.rawValue) now=\(describe(axFrame(element)))")
        }
        // Same pair again through the product path, which is what the workbench uses.
        let target = CGRect(x: 115, y: 109, width: 839, height: 833)
        let started = CFAbsoluteTimeGetCurrent()
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<[(identity: String, applied: Bool, frame: CGRect?, pending: Bool)], Never>) in
            windows.setFrames([(window, target)]) { continuation.resume(returning: $0) }
        }
        let elapsed = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
        log.append("setFrames applied=\(result.first?.applied == true ? 1 : 0) pending=\(result.first?.pending == true ? 1 : 0) ms=\(elapsed) now=\(describe(result.first?.frame))")
        report("axprobe", ok: true, detail: log.joined(separator: " | "), code: "info")
    }

    // MARK: - Re-entry, user adjustment, overlapping sessions

    func workbenchGuards() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("wbguard", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "3"]) else {
            report("wbguard", ok: false, detail: "fixture missing", code: "fixture"); return
        }
        let picked = Array(windowsOf("").prefix(2))
        guard picked.count == 2 else {
            report("wbguard", ok: false, detail: "need two fixture windows", code: "skipped"); return
        }
        let ids = picked.map(\.id)
        let before = await settle(ids)
        let service = coordinator.workbenches
        var notes: [String] = []
        var ok = true
        func check(_ condition: Bool, _ name: String) { if !condition { ok = false; notes.append(name) } }

        guard let first = service.create(name: "accept-guard-a-\(Int(Date().timeIntervalSince1970))", from: picked) else {
            report("wbguard", ok: false, detail: "create failed", code: "failed"); return
        }
        // Three presses while the first enter is still enumerating. Only one may run.
        service.enter(first.id)
        service.enter(first.id)
        service.enter(first.id)
        let stateAfterSpam = service.state
        check(stateAfterSpam == .entering || stateAfterSpam == .active, "reentered")
        await waitForArrangement()
        let arranged = await settle(ids)
        // Read the state at check time, not at report time: printing `service.state` while
        // building the report showed whatever the later steps had left behind and made a
        // restore failure look like an enter failure.
        let stateAfterArrangement = service.state
        check(stateAfterArrangement == .active, "not-active")

        // The person drags one window while the workbench is active. Leaving keeps it.
        let manual = CGRect(x: arranged[ids[0]]!.minX + 140, y: arranged[ids[0]]!.minY + 90,
                            width: arranged[ids[0]]!.width, height: arranged[ids[0]]!.height)
        let moved = await moveViaAX(ids[0], to: manual)
        let movedManually = await settle([ids[0]])
        service.leave()
        await waitForIdle()
        let afterLeave = await settle(ids)
        check(moved && distance(afterLeave[ids[0]], movedManually[ids[0]]) < 6, "user-position-lost")
        check(distance(afterLeave[ids[0]], before[ids[0]]) > 20, "user-position-reset")
        check(distance(afterLeave[ids[1]], before[ids[1]]) < 6, "other-not-restored")
        let afterLeaveState = service.state
        check(afterLeaveState == .idle, "leave-not-idle")

        // Leave and immediately enter another workbench: the second enter must be refused
        // while the first restore is running, not run on top of it.
        guard let second = service.create(name: "accept-guard-b-\(Int(Date().timeIntervalSince1970))", from: picked) else {
            report("wbguard", ok: false, detail: "second create failed", code: "failed"); return
        }
        service.enter(second.id)
        await waitForArrangement()
        let secondArranged = await settle(ids)
        service.leave()
        service.enter(first.id)
        check(service.state == .restoring || service.state == .entering, "overlapping-enter")
        let deadline = Date().addingTimeInterval(30)
        while service.state != .idle && Date() < deadline { try? await Task.sleep(for: .milliseconds(150)) }
        let afterSecond = await settle(ids)
        // Leaving the second workbench puts the windows back where they were before it,
        // which is the position the person left them in after the first one.
        check(distance(afterSecond[ids[0]], afterLeave[ids[0]]) < 6, "second-restore-wrong")
        check(distance(afterSecond[ids[1]], afterLeave[ids[1]]) < 6, "second-restore-wrong-2")
        try? await Task.sleep(for: .milliseconds(2500))
        let later = await settle(ids, timeout: 4)
        check(distance(later[ids[0]], afterSecond[ids[0]]) < 3 && distance(later[ids[1]], afterSecond[ids[1]]) < 3, "late-write")
        check(service.state == .idle, "not-idle")
        service.remove(first.id); service.remove(second.id)
        report("wbguard", ok: ok,
               detail: "spam=\(stateAfterSpam) afterArrange=\(stateAfterArrangement) before=\(describe(before)) arranged=\(describe(arranged)) afterLeave=\(describe(afterLeave)) afterSecond=\(describe(afterSecond)) later=\(describe(later)) failed=\(notes.joined(separator: "+"))",
               code: ok ? "ok" : notes.first ?? "failed")
    }

    // MARK: - Persistence failure, partial failure, retry

    func workbenchWriteFailure() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("wbdisk", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "3"]) else {
            report("wbdisk", ok: false, detail: "fixture missing", code: "skipped"); return
        }
        let picked = Array(windowsOf("").prefix(2))
        guard picked.count == 2 else {
            report("wbdisk", ok: false, detail: "need two fixture windows", code: "skipped"); return
        }
        let ids = picked.map(\.id)
        let before = await settle(ids)
        let service = coordinator.workbenches
        guard let workbench = service.create(name: "accept-disk-\(Int(Date().timeIntervalSince1970))", from: picked) else {
            report("wbdisk", ok: false, detail: "create failed", code: "failed"); return
        }
        RecoveryFaultInjection.shared.block(["workbench-state.json"])
        service.enter(workbench.id)
        try? await Task.sleep(for: .milliseconds(1800))
        let unchanged = await settle(ids, timeout: 4)
        let untouched = ids.allSatisfy { distance(unchanged[$0], before[$0]) < 4 }
        let idle = service.state == .idle
        let notice = state.notice ?? ""
        let noRecord = !FileManager.default.fileExists(atPath: state.directory.appendingPathComponent("workbench-state.json").path)
        RecoveryFaultInjection.shared.block([])
        service.remove(workbench.id)
        report("wbdisk", ok: untouched && idle && noRecord,
               detail: "untouched=\(untouched) idle=\(idle) record=\(!noRecord) notice=\(notice.prefix(40))",
               code: !untouched ? "moved-without-record" : (idle && noRecord ? "ok" : "state"))
    }

    /// One application stops answering Accessibility while the restore is running. The
    /// windows that could be confirmed are restored, the record keeps the rest, and the
    /// retry finishes the job.
    /// Freeze → timeout → keep the record → thaw → late write → restore again.
    ///
    /// The point is not "an error was reported": it is that a restore which cannot be
    /// *proven* never commits. After the first leave the record must still be on disk and
    /// must still describe the windows as pending; a late AX write that lands after the
    /// deadline must not have been able to delete it; and the retry must end with every
    /// window at its recorded original.
    func workbenchPartialRestore() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("wbpfail", ok: false, detail: "no accessibility", code: "skipped"); return }
        let freezeMs = 10_000
        guard await launchFixture("", ["--windows", "3"]),
              // Longer than the restore budget; the transaction must give up and keep the
              // record instead of succeeding during the freeze, and the writes it issued to
              // the frozen process must land after the budget expired.
              await launchFixture("B", ["--windows", "2", "--freeze-ms", "\(freezeMs)"]) else {
            report("wbpfail", ok: false, detail: "fixtures missing", code: "fixture"); return
        }
        let picked = Array(windowsOf("").prefix(2)) + Array(windowsOf("B").prefix(1))
        guard picked.count == 3 else {
            report("wbpfail", ok: false, detail: "need three fixture windows", code: "skipped"); return
        }
        let ids = picked.map(\.id)
        let before = await settle(ids)
        let service = coordinator.workbenches
        let recordURL = state.directory.appendingPathComponent("workbench-state.json")
        guard let workbench = service.create(name: "accept-partial-\(Int(Date().timeIntervalSince1970))", from: picked) else {
            report("wbpfail", ok: false, detail: "create failed", code: "failed"); return
        }
        service.enter(workbench.id)
        await waitForArrangement()
        _ = await settle(ids)
        // Freeze only the blocking fixture, then leave while it cannot answer.
        let frozenID = picked.last!.id
        let freezeAt = Date()
        // Freeze only fixture B. A system-wide freeze made every member window unreadable,
        // so the step never exercised "some restored, one pending" and could not tell a
        // late write from a desktop that never moved.
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("dev.local.DesktopHub.fixture.freeze"), object: nil,
            userInfo: ["target": fixtureBundle("B")], deliverImmediately: true)
        try? await Task.sleep(for: .milliseconds(120))
        // The frozen application must not hold the main thread while its AX read times
        // out. The read is off-main now; this probe catches a regression back to a
        // synchronous 0.5 s stall on the failure path.
        let leaveProbe = MainThreadStallProbe()
        leaveProbe.start()
        service.leave()
        let deadline = Date().addingTimeInterval(30)
        while service.state != .failed && service.state != .idle && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(200))
        }
        let leaveStall = leaveProbe.stop()
        let failedState = service.state
        let unresolved = service.unresolvedTitles.count
        let recordAfterTimeout = FileManager.default.fileExists(atPath: recordURL.path)
        let pendingInRecord = RecoveryStore.read(WorkbenchSession.self, from: recordURL)?.pending.count ?? -1

        // Wait until just before the fixture thaws, without touching the record. Its cached
        // frame is the grid position; a successful restore must not have moved it (the app
        // could not answer), so this is the "before the late write" state.
        let beforeThaw = freezeAt.addingTimeInterval(Double(freezeMs) / 1000 - 0.8)
        while Date() < beforeThaw { try? await Task.sleep(for: .milliseconds(100)) }
        let pendingBeforeLate = RecoveryStore.read(WorkbenchSession.self, from: recordURL)?.pending.count ?? -1
        let gridFrame = windowServerFrame(frozenID)
        let gridded = distance(gridFrame, before[frozenID]) > 8

        // Thaw. The queued position/size writes are delivered now, after the transaction
        // already failed. Poll the window server until the frame actually moves, so this
        // step proves the late write happened instead of assuming it.
        let afterThaw = freezeAt.addingTimeInterval(Double(freezeMs) / 1000 + 0.2)
        while Date() < afterThaw { try? await Task.sleep(for: .milliseconds(100)) }
        await windows.refresh()
        var thawedFrame = windowServerFrame(frozenID)
        let lateDeadline = Date().addingTimeInterval(4)
        while Date() < lateDeadline, distance(gridFrame, thawedFrame) <= 8 {
            try? await Task.sleep(for: .milliseconds(100))
            thawedFrame = windowServerFrame(frozenID)
        }
        let lateWriteObserved = distance(gridFrame, thawedFrame) > 8
        let recordAfterLateWrites = FileManager.default.fileExists(atPath: recordURL.path)
        let pendingAfterLate = RecoveryStore.read(WorkbenchSession.self, from: recordURL)?.pending.count ?? -1
        let lateFinal = await settle(ids, timeout: 8)

        // Restore again from the same record.
        service.retryRestore()
        let retryDeadline = Date().addingTimeInterval(40)
        while service.state != .idle && Date() < retryDeadline { try? await Task.sleep(for: .milliseconds(200)) }
        let retryState = service.state
        let final = await settle(ids, timeout: 10)
        let allBack = ids.allSatisfy { distance(final[$0], before[$0]) < 6 }
        let recordGone = !FileManager.default.fileExists(atPath: recordURL.path)
        service.remove(workbench.id)
        // The scenario is only proven if the late write actually happened (`gridded` +
        // `lateWriteObserved`), the record and its pending entry survived it, and the retry
        // then verified every window before deleting the record.
        let ok = failedState == .failed && unresolved >= 1 && recordAfterTimeout && pendingInRecord >= 1
            && gridded && lateWriteObserved && recordAfterLateWrites
            && pendingBeforeLate >= 1 && pendingAfterLate == pendingBeforeLate
            && retryState == .idle && allBack && recordGone && leaveStall < 150
        report("wbpfail", ok: ok,
               detail: "state=\(failedState) unresolved=\(unresolved) leaveMaxStallMs=\(String(format: "%.1f", leaveStall)) recordAfterTimeout=\(recordAfterTimeout) pendingInRecord=\(pendingInRecord) gridded=\(gridded) pendingBeforeLate=\(pendingBeforeLate) pendingAfterLate=\(pendingAfterLate) recordAfterLateWrites=\(recordAfterLateWrites) gridFrame=\(gridFrame.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "nil") thawedFrame=\(thawedFrame.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "nil") lateWrite=\(lateWriteObserved) late=\(describe(lateFinal)) retryState=\(retryState) allBack=\(allBack) recordGone=\(recordGone) before=\(describe(before)) final=\(describe(final))",
               code: leaveStall >= 150 ? "main-thread-stall"
                   : (failedState != .failed ? "committed-too-early"
                      : (!recordAfterTimeout ? "record-deleted"
                         : (!gridded ? "not-arranged"
                            : (!lateWriteObserved ? "late-write-not-observed"
                               : (!recordAfterLateWrites || pendingAfterLate < 1 ? "record-lost-after-late-write"
                                  : (allBack && recordGone ? "ok" : "retry-incomplete")))))))
    }

    // MARK: - Remaining synchronous AX boundaries

    /// Entering reads every member's original frame; putting one window back reads that
    /// window. Both used to do it on the main thread with whatever AX timeout the previous
    /// enumeration left behind, so one frozen member could block the panel for 120 ms or
    /// more. The stall probe is the assertion, not the total duration: waiting for a frozen
    /// application is allowed, freezing the UI while waiting is not.
    func workbenchSyncStalls() async {
        useMainDisplay()
        guard Permissions.accessibility else {
            report("wbsync", ok: false, detail: "no accessibility", code: "skipped"); return
        }
        let freezeMs = 20_000
        guard await launchFixture("", ["--windows", "3"]),
              await launchFixture("B", ["--windows", "2", "--freeze-ms", "\(freezeMs)"]) else {
            report("wbsync", ok: false, detail: "fixtures missing", code: "fixture"); return
        }
        let picked = Array(windowsOf("").prefix(2)) + Array(windowsOf("B").prefix(1))
        guard picked.count == 3, let frozen = picked.last else {
            terminateFixture(""); terminateFixture("B")
            report("wbsync", ok: false, detail: "need three fixture windows", code: "skipped"); return
        }
        let ids = picked.map(\.id)
        let frozenID = frozen.id
        let before = await settle(ids)
        let service = coordinator.workbenches
        let recordURL = state.directory.appendingPathComponent("workbench-state.json")
        guard let workbench = service.create(name: "accept-sync-\(Int(Date().timeIntervalSince1970))", from: picked),
              let frozenMember = workbench.members.first(where: { $0.windowIdentity == frozenID }) else {
            terminateFixture(""); terminateFixture("B")
            report("wbsync", ok: false, detail: "create failed", code: "failed"); return
        }

        // A background app's 20 ms timer is coalesced by the system, which reads as a
        // 300–400 ms "stall" even when the main thread is idle. Bring the app forward so
        // the probe measures work, not App Nap.
        func activateForProbe() async {
            NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(for: .milliseconds(120))
        }

        // Warm entry first: it gives the workbench a confirmed arrangement and makes the
        // second entry exercise the read, not a first-time allocation.
        await activateForProbe()
        var probe = MainQueueLatencyProbe()
        probe.start()
        service.enter(workbench.id)
        await waitForArrangement()
        let warmEnterStall = probe.stop()
        let warmEnterAt = probe.worstWallClock
        _ = await settle(ids)
        service.leave()
        await waitForIdle()
        let restoredWarm = await settle(ids)

        // Freeze B, then enter. The original-frame read is the boundary under test.
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("dev.local.DesktopHub.fixture.freeze"), object: nil,
            userInfo: ["target": fixtureBundle("B")], deliverImmediately: true)
        try? await Task.sleep(for: .milliseconds(150))
        await activateForProbe()
        probe = MainQueueLatencyProbe()
        probe.start()
        service.enter(workbench.id)
        await waitForArrangement()
        let frozenEnterStall = probe.stop()
        let frozenEnterAt = probe.worstWallClock
        let entered = service.state == .active
        let settleStarted = CFAbsoluteTimeGetCurrent()
        // The frozen member cannot be read until it thaws; checking the two responsive
        // windows proves the arrangement without waiting out an unreadable batch.
        let arranged = await settle(picked.dropLast().map(\.id), timeout: 6)
        PerfLog.mark("accept.wbsync.settle", String(format: "ms=%.1f", (CFAbsoluteTimeGetCurrent() - settleStarted) * 1000))

        // Put the frozen member back. Current code reads its live frame synchronously
        // before deciding; the probe must stay below the threshold even while the read
        // waits out the AX timeout.
        await activateForProbe()
        probe = MainQueueLatencyProbe()
        probe.start()
        func visibleWindows() -> String {
            NSApp.windows.filter(\.isVisible)
                .map { "\(type(of: $0)):\($0.title.isEmpty ? "-" : $0.title)" }
                .joined(separator: "|")
        }
        PerfLog.mark("accept.wbsync.putback.begin",
                     "windows=\(visibleWindows()) notice=\((state.notice ?? "nil").prefix(40))")
        service.putBack(frozenMember, from: workbench.id)
        try? await Task.sleep(for: .milliseconds(2500))
        let putBackStall = probe.stop()
        PerfLog.mark("accept.wbsync.putback.end",
                     "ms=\(String(format: "%.1f", putBackStall)) at=\(String(format: "%.3f", probe.worstWallClock)) windows=\(visibleWindows()) notice=\((state.notice ?? "nil").prefix(40))")
        let putBackAt = probe.worstWallClock
        let pendingAfterPutBack = RecoveryStore.read(WorkbenchSession.self, from: recordURL)?.pending.count ?? -1
        let recordAfterPutBack = FileManager.default.fileExists(atPath: recordURL.path)

        // Thaw and finish with a real restore, so the step leaves no fixture in a grid.
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("dev.local.DesktopHub.fixture.thaw"), object: nil,
            userInfo: ["target": fixtureBundle("B")], deliverImmediately: true)
        try? await Task.sleep(for: .milliseconds(300))
        await windows.refresh()
        if service.state == .failed { service.retryRestore() }
        if service.state == .active { service.leave() }
        await waitForIdle(timeout: 40)
        let final = await settle(ids)
        let allBack = ids.allSatisfy { distance(final[$0], before[$0]) < 6 }
        let recordGone = !FileManager.default.fileExists(atPath: recordURL.path)
        let idle = service.state == .idle
        let movedWarm = ids.allSatisfy { distance(restoredWarm[$0], before[$0]) < 6 }
        let twoArranged = picked.dropLast().allSatisfy { distance(arranged[$0.id], before[$0.id]) > 8 }

        // Normal quit runs the same asynchronous `leave()` transaction before terminating.
        // Measure that phase here: it must not block the main thread even when the grid
        // cells have to shrink back to the original sizes.
        var normalQuitStall = -1.0
        var normalQuitAllBack = false
        var normalQuitRecordGone = false
        if idle, allBack, recordGone,
           let live = service.workbenches.first(where: { $0.id == workbench.id }), !live.members.isEmpty {
            service.enter(workbench.id)
            await waitForArrangement()
            _ = await settle(picked.dropLast().map(\.id), timeout: 6)
            if service.state == .active, !service.arranging {
                let quitProbe = MainQueueLatencyProbe()
                quitProbe.start()
                service.leave()
                await waitForIdle(timeout: 20)
                normalQuitStall = quitProbe.stop()
                let afterQuit = await settle(picked.dropLast().map(\.id), timeout: 6)
                normalQuitAllBack = picked.dropLast().allSatisfy { distance(afterQuit[$0.id], before[$0.id]) < 6 }
                normalQuitRecordGone = !FileManager.default.fileExists(atPath: recordURL.path)
            }
        }
        service.remove(workbench.id)
        terminateFixture(""); terminateFixture("B")

        let stallLimit = 50.0
        let quitStallLimit = 80.0
        let ok = entered && movedWarm && twoArranged && recordAfterPutBack && pendingAfterPutBack >= 1
            && idle && allBack && recordGone
            && warmEnterStall < stallLimit && frozenEnterStall < stallLimit && putBackStall < stallLimit
            && normalQuitStall >= 0 && normalQuitStall < quitStallLimit
            && normalQuitAllBack && normalQuitRecordGone
        let code: String
        if warmEnterStall >= stallLimit { code = "warm-enter-main-stall" }
        else if frozenEnterStall >= stallLimit { code = "enter-main-stall" }
        else if putBackStall >= stallLimit { code = "putback-main-stall" }
        else if normalQuitStall >= quitStallLimit { code = "normal-quit-stall" }
        else if !entered || !movedWarm || !twoArranged { code = "not-arranged" }
        else if !recordAfterPutBack || pendingAfterPutBack < 1 { code = "putback-resolved-unproven" }
        else if !idle || !allBack || !recordGone { code = "cleanup-incomplete" }
        else if normalQuitStall < 0 || !normalQuitAllBack || !normalQuitRecordGone { code = "normal-quit-incomplete" }
        else { code = "ok" }
        report("wbsync", ok: ok,
               detail: "warmEnterMaxStallMs=\(String(format: "%.1f", warmEnterStall))@\(String(format: "%.3f", warmEnterAt)) frozenEnterMaxStallMs=\(String(format: "%.1f", frozenEnterStall))@\(String(format: "%.3f", frozenEnterAt)) putBackMaxStallMs=\(String(format: "%.1f", putBackStall))@\(String(format: "%.3f", putBackAt)) normalQuitMaxStallMs=\(String(format: "%.1f", normalQuitStall)) normalQuitAllBack=\(normalQuitAllBack) normalQuitRecordGone=\(normalQuitRecordGone) entered=\(entered) twoArranged=\(twoArranged) pendingAfterPutBack=\(pendingAfterPutBack) recordAfterPutBack=\(recordAfterPutBack) finalState=\(service.state) allBack=\(allBack) recordGone=\(recordGone) before=\(describe(before)) arranged=\(describe(arranged)) final=\(describe(final))",
               code: code)
    }

    // MARK: - Quit during a restore

    private var quitExpectationURL: URL { state.directory.appendingPathComponent("accept-workbench-quit.json") }

    /// Last recorded value of a named PerfLog mark. Quit timing is written synchronously
    /// from the previous process, so it outlives the launch that produced it.
    private func lastPerfMark(_ name: String) -> (line: String, ms: Double)? {
        guard let path = PerfLog.path,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").reversed() where line.contains(name) {
            guard let range = line.range(of: "ms=") else { return (String(line), -1) }
            let number = line[range.upperBound...].prefix { $0.isNumber || $0 == "." }
            return (String(line), Double(number) ?? -1)
        }
        return nil
    }

    /// Leaves a workbench against a frozen application, then quits normally while the
    /// restore is still in flight. The second launch checks that the record survived, the
    /// queued write landed, and a later transaction proved the desktop before deleting it.
    func workbenchQuitDuringRestore() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("wbquit", ok: false, detail: "no accessibility", code: "skipped"); return }
        // A safety net, not the test duration: the check phase sends a targeted thaw after
        // it has observed the kept record and the grid frame.
        let freezeMs = 60_000
        guard await launchFixture("", ["--windows", "3"]),
              await launchFixture("B", ["--windows", "2", "--freeze-ms", "\(freezeMs)"]) else {
            report("wbquit", ok: false, detail: "fixtures missing", code: "fixture"); return
        }
        let picked = Array(windowsOf("").prefix(2)) + Array(windowsOf("B").prefix(1))
        guard picked.count == 3 else { report("wbquit", ok: false, detail: "need three windows", code: "skipped"); return }
        let ids = picked.map(\.id)
        let frozenID = picked.last!.id
        let frozenWindowID = picked.last!.windowID
        let before = await settle(ids)
        let service = coordinator.workbenches
        let recordURL = state.directory.appendingPathComponent("workbench-state.json")
        guard let workbench = service.create(name: "accept-quit-\(Int(Date().timeIntervalSince1970))", from: picked) else {
            report("wbquit", ok: false, detail: "create failed", code: "failed"); return
        }
        service.enter(workbench.id)
        await waitForArrangement()
        let arranged = await settle(ids)
        guard ids.allSatisfy({ distance(arranged[$0], before[$0]) > 8 }) else {
            report("wbquit", ok: false,
                   detail: "arrangement did not move every window before=\(describe(before)) arranged=\(describe(arranged))",
                   code: "not-arranged")
            return
        }
        let freezeAt = Date()
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("dev.local.DesktopHub.fixture.freeze"), object: nil,
            userInfo: ["target": fixtureBundle("B")], deliverImmediately: true)
        try? await Task.sleep(for: .milliseconds(120))
        service.leave()
        // Give the planning read and the first placement batch time to issue writes to the
        // frozen application, but quit long before the batch can finish failing.
        let deadline = Date().addingTimeInterval(5)
        while service.state != .restoring && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        try? await Task.sleep(for: .milliseconds(600))
        let stateAtQuit = service.state
        let pendingAtQuit = RecoveryStore.read(WorkbenchSession.self, from: recordURL)?.pending.count ?? -1
        let payload: [String: Any] = [
            "workbench": workbench.id.uuidString,
            "frames": Dictionary(uniqueKeysWithValues: before.map { ($0.key, [$0.value.minX, $0.value.minY, $0.value.width, $0.value.height]) }),
            "arranged": Dictionary(uniqueKeysWithValues: arranged.map { ($0.key, [$0.value.minX, $0.value.minY, $0.value.width, $0.value.height]) }),
            "ids": ids,
            "frozen": frozenID,
            "frozenWindowID": frozenWindowID.map { Int($0) } ?? 0,
            "freezeAt": freezeAt.timeIntervalSince1970,
            "freezeMs": freezeMs,
            "pendingAtQuit": pendingAtQuit
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload) { try? data.write(to: quitExpectationURL) }
        let ready = stateAtQuit == .restoring && pendingAtQuit >= 1
        PerfLog.mark("accept.wbquit.ready", "state=\(stateAtQuit) pending=\(pendingAtQuit) workbench=\(workbench.id.uuidString.prefix(8))")
        report("wbquit", ok: ready,
               detail: "state=\(stateAtQuit) pendingAtQuit=\(pendingAtQuit) arranged=\(describe(arranged))",
               code: ready ? "quitting-mid-restore" : (stateAtQuit == .restoring ? "no-pending" : "restore-finished-early"))
        try? await Task.sleep(for: .milliseconds(400))
        NSApp.terminate(nil)
    }

    /// Runs on the next launch. The app should have failed its first recovery against the
    /// still-frozen application and kept the record; after thaw the queued write lands and
    /// a retry must prove every window before the record disappears.
    func workbenchQuitCheck() async {
        guard Permissions.accessibility else { report("wbquitcheck", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard let data = try? Data(contentsOf: quitExpectationURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["frames"] as? [String: [Double]],
              let rawArranged = object["arranged"] as? [String: [Double]],
              let ids = object["ids"] as? [String],
              let frozen = object["frozen"] as? String,
              let freezeMs = (object["freezeMs"] as? NSNumber)?.intValue,
              let pendingAtQuit = (object["pendingAtQuit"] as? NSNumber)?.intValue else {
            report("wbquitcheck", ok: false, detail: "no expectation from the first launch", code: "skipped"); return
        }
        let expected = raw.compactMapValues { values -> CGRect? in
            guard values.count == 4 else { return nil }
            return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        let arranged = rawArranged.compactMapValues { values -> CGRect? in
            guard values.count == 4 else { return nil }
            return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        let frozenWindowID = (object["frozenWindowID"] as? NSNumber)?.uint32Value
        let frozenPID = frozen.split(separator: ":").first.flatMap { Int32(String($0)) }
        let service = coordinator.workbenches
        let recordURL = state.directory.appendingPathComponent("workbench-state.json")
        // The previous process quit while a restore was in flight. That path must not wait
        // on AX: it can only keep the record and let the next launch prove the desktop.
        let quitRestoreMs = lastPerfMark("app.quit.restore")?.ms ?? -1
        let quitStopMs = lastPerfMark("app.quit.stop")?.ms ?? -1
        await windows.refresh()
        // The launch recovery must not be able to prove a frozen window.
        let launchDeadline = Date().addingTimeInterval(25)
        while service.state != .failed && service.state != .idle && Date() < launchDeadline {
            try? await Task.sleep(for: .milliseconds(200))
        }
        let afterLaunch = service.state
        let recordKept = FileManager.default.fileExists(atPath: recordURL.path)
        let pendingAfterLaunch = RecoveryStore.read(WorkbenchSession.self, from: recordURL)?.pending.count ?? -1
        func frozenFrame() -> CGRect? {
            if let frozenWindowID, frozenWindowID != 0,
               let frame = windowServerFrame(windowID: CGWindowID(frozenWindowID)) { return frame }
            if let frozenPID, let frame = windowServerFrame(pid: frozenPID, near: arranged[frozen]) { return frame }
            return frozenWindowServerFrame(id: frozen, bundle: fixtureBundle("B"), near: arranged[frozen])
        }

        // Capture the window-server frame while the fixture is still frozen, then thaw it
        // explicitly and poll for the queued write. This is independent of the app's
        // Accessibility queue and does not depend on how long the next phase took to start.
        let gridFrame = frozenFrame()
        let gridded = gridFrame != nil && distance(gridFrame, expected[frozen]) > 8
        PerfLog.mark("accept.wbquit.grid",
                     "frame=\(gridFrame.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "nil") gridded=\(gridded) freezeSafetyMs=\(freezeMs)")
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("dev.local.DesktopHub.fixture.thaw"), object: nil,
            userInfo: ["target": fixtureBundle("B")], deliverImmediately: true)
        PerfLog.mark("accept.wbquit.thaw", "target=\(fixtureBundle("B"))")
        var thawedFrame = frozenFrame()
        let lateDeadline = Date().addingTimeInterval(5)
        while Date() < lateDeadline, distance(gridFrame, thawedFrame) <= 8 {
            try? await Task.sleep(for: .milliseconds(100))
            thawedFrame = frozenFrame()
        }
        let lateWriteObserved = gridFrame != nil && thawedFrame != nil && distance(gridFrame, thawedFrame) > 8

        if service.state == .failed { service.retryRestore() }
        let retryDeadline = Date().addingTimeInterval(40)
        while service.state != .idle && Date() < retryDeadline {
            try? await Task.sleep(for: .milliseconds(200))
        }
        let finalState = service.state
        let final = await settle(ids)
        let allBack = ids.allSatisfy { distance(final[$0], expected[$0]) < 6 }
        let recordGone = !FileManager.default.fileExists(atPath: recordURL.path)
        try? FileManager.default.removeItem(at: quitExpectationURL)
        terminateFixture("")
        terminateFixture("B")
        // A queued AX request does not necessarily outlive the client that posted it;
        // `lateWriteObserved` is therefore informational here. The guarantee being tested
        // is the record: the first process quit with the restore unresolved, the next
        // launch could not read the frozen app and kept it, and a later transaction proved
        // the desktop. The live-process late-write case is covered by `wbpfail`.
        let quiet = quitRestoreMs >= 0 && quitRestoreMs < 250
        let ok = pendingAtQuit >= 1 && afterLaunch == .failed && recordKept && pendingAfterLaunch >= 1
            && finalState == .idle && allBack && recordGone && quiet
        let code: String
        if pendingAtQuit < 1 { code = "nothing-pending-at-quit" }
        else if afterLaunch != .failed { code = "launch-did-not-fail" }
        else if !recordKept || pendingAfterLaunch < 1 { code = "record-deleted" }
        else if finalState != .idle { code = "retry-incomplete" }
        else if !allBack { code = "not-restored" }
        else if !recordGone { code = "record-kept" }
        else if !quiet { code = "quit-restore-blocked" }
        else { code = "ok" }
        report("wbquitcheck", ok: ok,
               detail: "pendingAtQuit=\(pendingAtQuit) afterLaunch=\(afterLaunch) recordKept=\(recordKept) pendingAfterLaunch=\(pendingAfterLaunch) gridded=\(gridded) gridFrame=\(gridFrame.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "nil") thawedFrame=\(thawedFrame.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "nil") lateWrite=\(lateWriteObserved) quitRestoreMs=\(String(format: "%.1f", quitRestoreMs)) quitStopMs=\(String(format: "%.1f", quitStopMs)) finalState=\(finalState) allBack=\(allBack) recordGone=\(recordGone) expected=\(describe(expected)) final=\(describe(final))",
               code: code)
    }

    // MARK: - Normal quit

    private var normalQuitURL: URL { state.directory.appendingPathComponent("accept-workbench-quitnormal.json") }

    /// The product's own quit path: leave the workbench asynchronously, then terminate.
    /// The first launch writes the expected frames and quits; the next launch proves the
    /// desktop is back and the record was deleted *before* termination, not by recovery.
    func workbenchNormalQuit() async {
        useMainDisplay()
        guard Permissions.accessibility else {
            report("wbquitnormal", ok: false, detail: "no accessibility", code: "skipped"); return
        }
        guard await launchFixture("", ["--windows", "3"]) else {
            report("wbquitnormal", ok: false, detail: "fixture missing", code: "fixture"); return
        }
        let picked = Array(windowsOf("").prefix(2))
        guard picked.count == 2 else {
            terminateFixture("")
            report("wbquitnormal", ok: false, detail: "need two windows", code: "skipped"); return
        }
        let ids = picked.map(\.id)
        let before = await settle(ids)
        let service = coordinator.workbenches
        guard let workbench = service.create(name: "accept-quitnormal-\(Int(Date().timeIntervalSince1970))", from: picked) else {
            terminateFixture("")
            report("wbquitnormal", ok: false, detail: "create failed", code: "failed"); return
        }
        service.enter(workbench.id)
        await waitForArrangement()
        let arranged = await settle(ids)
        let moved = ids.allSatisfy { distance(arranged[$0], before[$0]) > 8 }
        let payload: [String: Any] = [
            "workbench": workbench.id.uuidString,
            "ids": ids,
            "frames": Dictionary(uniqueKeysWithValues: before.map { ($0.key, [$0.value.minX, $0.value.minY, $0.value.width, $0.value.height]) }),
            "arranged": Dictionary(uniqueKeysWithValues: arranged.map { ($0.key, [$0.value.minX, $0.value.minY, $0.value.width, $0.value.height]) })
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload) { try? data.write(to: normalQuitURL) }
        PerfLog.mark("accept.wbquitnormal.ready",
                     "moved=\(moved) before=\(describe(before)) arranged=\(describe(arranged))")
        report("wbquitnormal", ok: moved,
               detail: "moved=\(moved) before=\(describe(before)) arranged=\(describe(arranged))",
               code: moved ? "quitting-normal" : "not-arranged")
        try? await Task.sleep(for: .milliseconds(300))
        // Exercise the real app-menu Quit item, including its target. Calling
        // `coordinator.quit()` here would leave the menu wiring untested.
        let quitItem = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items)
            .first { $0.keyEquivalent == "q" && $0.action != nil }
        if let quitItem, let action = quitItem.action {
            NSApp.sendAction(action, to: quitItem.target, from: quitItem)
        } else {
            coordinator.quit()
        }
        // Keep this step alive while the asynchronous leave runs. Returning here would let
        // the runner write `accept.end`, and the driver would race us with its own quit.
        try? await Task.sleep(for: .seconds(10))
        NSApp.terminate(nil)
    }

    /// Runs on the next launch after a normal quit. The record must already be gone before
    /// recovery can claim credit, and the frames must be the recorded originals.
    func workbenchNormalQuitCheck() async {
        guard let data = try? Data(contentsOf: normalQuitURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["frames"] as? [String: [Double]],
              let ids = object["ids"] as? [String] else {
            report("wbquitnormalcheck", ok: false, detail: "no expectation from the first launch", code: "skipped"); return
        }
        let expected = raw.compactMapValues { values -> CGRect? in
            guard values.count == 4 else { return nil }
            return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        let service = coordinator.workbenches
        let recordURL = state.directory.appendingPathComponent("workbench-state.json")
        let restore = lastPerfMark("app.quit.restore")
        let prepared = restore?.line.contains("prepared=1") ?? false
        let cleanAtQuit = restore?.line.contains("wb=idle") ?? false
        await windows.refresh()
        let final = await settle(ids)
        let allBack = ids.allSatisfy { distance(final[$0], expected[$0]) < 6 }
        let recordGone = !FileManager.default.fileExists(atPath: recordURL.path)
        let idle = service.state == .idle
        try? FileManager.default.removeItem(at: normalQuitURL)
        terminateFixture("")
        let ok = prepared && cleanAtQuit && allBack && recordGone && idle
        let code: String
        if !prepared { code = "not-prepared-quit" }
        else if !cleanAtQuit { code = "restore-not-clean-at-quit" }
        else if !allBack { code = "not-restored" }
        else if !recordGone { code = "record-kept" }
        else if !idle { code = "not-idle" }
        else { code = "ok" }
        report("wbquitnormalcheck", ok: ok,
               detail: "prepared=\(prepared) cleanAtQuit=\(cleanAtQuit) state=\(service.state) allBack=\(allBack) recordGone=\(recordGone) expected=\(describe(expected)) final=\(describe(final))",
               code: code)
    }

    // MARK: - Crash recovery

    private var expectationURL: URL { state.directory.appendingPathComponent("accept-workbench-expect.json") }

    /// Arranges a workbench and then kills the process, exactly like a crash: no
    /// `applicationWillTerminate`, no normal cleanup.
    func workbenchCrash() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("wbcrash", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "3"]) else {
            report("wbcrash", ok: false, detail: "fixture missing", code: "skipped"); return
        }
        let picked = Array(windowsOf("").prefix(2))
        guard picked.count == 2 else {
            report("wbcrash", ok: false, detail: "need two fixture windows", code: "skipped"); return
        }
        let ids = picked.map(\.id)
        let before = await settle(ids)
        let service = coordinator.workbenches
        guard let workbench = service.create(name: "accept-crash-\(Int(Date().timeIntervalSince1970))", from: picked) else {
            report("wbcrash", ok: false, detail: "create failed", code: "failed"); return
        }
        service.enter(workbench.id)
        await waitForArrangement()
        let arranged = await settle(ids)
        let moved = ids.contains { distance(before[$0], arranged[$0]) > 8 }
        let record = FileManager.default.fileExists(atPath: state.directory.appendingPathComponent("workbench-state.json").path)
        let payload: [String: Any] = ["workbench": workbench.id.uuidString,
                                      "frames": Dictionary(uniqueKeysWithValues: before.map { ($0.key, [$0.value.minX, $0.value.minY, $0.value.width, $0.value.height]) }),
                                      "ids": ids]
        if let data = try? JSONSerialization.data(withJSONObject: payload) { try? data.write(to: expectationURL) }
        PerfLog.mark("accept.wbcrash.ready", "moved=\(moved) record=\(record) windows=\(ids.count)")
        report("wbcrash", ok: moved && record, detail: "moved=\(moved) record=\(record)", code: moved && record ? "killed" : "setup-failed")
        try? await Task.sleep(for: .milliseconds(400))
        kill(getpid(), SIGKILL)
    }

    /// Runs on the next launch: the record must still be there, the windows must go back,
    /// and the record must disappear only after that.
    func workbenchCrashCheck() async {
        guard Permissions.accessibility else { report("wbcrashcheck", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard let data = try? Data(contentsOf: expectationURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["frames"] as? [String: [Double]], let ids = object["ids"] as? [String] else {
            report("wbcrashcheck", ok: false, detail: "no expectation from the first launch", code: "skipped"); return
        }
        let expected = raw.compactMapValues { values -> CGRect? in
            guard values.count == 4 else { return nil }
            return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        // The recovery runs at launch; wait for it to finish rather than sampling once.
        let service = coordinator.workbenches
        let deadline = Date().addingTimeInterval(30)
        await windows.refresh()
        while service.state != .idle && Date() < deadline { try? await Task.sleep(for: .milliseconds(250)) }
        let final = await settle(ids)
        let allBack = ids.allSatisfy { distance(final[$0], expected[$0]) < 6 }
        let recordGone = !FileManager.default.fileExists(atPath: state.directory.appendingPathComponent("workbench-state.json").path)
        let stateNow = service.state
        try? FileManager.default.removeItem(at: expectationURL)
        report("wbcrashcheck", ok: allBack && recordGone && stateNow == .idle,
               detail: "state=\(stateNow) allBack=\(allBack) recordGone=\(recordGone) expected=\(describe(expected)) final=\(describe(final))",
               code: !allBack ? "not-restored" : (recordGone ? "ok" : "record-kept"))
    }

    // MARK: - Focus mode

    private var focusRecordURL: URL { state.directory.appendingPathComponent("focus-mode.json") }
    private func hiddenState(_ bundle: String) -> Bool? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.isHidden
    }
    /// `hide()`/`unhide()` are asynchronous; a single read one frame later is a coin flip.
    @discardableResult
    private func waitHidden(_ bundle: String, _ expected: Bool, timeout: Double = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if hiddenState(bundle) == expected { return true }
            try? await Task.sleep(for: .milliseconds(60))
        }
        return hiddenState(bundle) == expected
    }
    /// What the fixture process itself says it received. This is what separates "the hide
    /// request never arrived" from "it arrived and the app is busy".
    private func fixtureState(_ suffix: String) -> String {
        let tag = suffix.isEmpty ? "A" : suffix
        let url = URL(fileURLWithPath: "/tmp/switcher-fixture-state-\(tag).json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "none" }
        let event = object["event"] as? String ?? "?"
        let hidden = (object["hidden"] as? Bool) == true ? 1 : 0
        return "\(event)hidden=\(hidden)"
    }
    private func waitForFocusState(_ state: FocusModeEngine.State, timeout: Double = 20) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while coordinator.focusMode.state != state, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(60))
        }
        return coordinator.focusMode.state == state
    }
    private func record(_ suffix: String) -> FocusModeEngine.Record? {
        RecoveryStore.read(FocusModeEngine.Snapshot.self, from: focusRecordURL)?
            .records.first { $0.bundleID == fixtureBundle(suffix) }
    }

    /// Ownership, user intent, focus, and the main-thread cost of entering and leaving.
    ///
    /// Every assertion here reads the *real* hidden state of a running application. The
    /// engine's own timeline is reported with the result so a failure says which step
    /// broke (request, confirmation, or restore) instead of only "hidden=0".
    func focusModeFlow() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("focusflow", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "2"]),
              await launchFixture("B", ["--windows", "2"]),
              await launchFixture("C", ["--windows", "2"]) else {
            report("focusflow", ok: false, detail: "fixtures missing", code: "fixture"); return
        }
        let keep = fixtureBundle(""), other = fixtureBundle("B"), third = fixtureBundle("C")
        let engine = coordinator.focusMode
        engine.restrictTo(bundleIDs: [keep, other, third])
        var notes: [String] = []
        var failures: [String] = []
        var ok = true
        func check(_ condition: Bool, _ name: String) { if !condition { ok = false; failures.append(name) } }

        // 1. Enter, measuring the main thread. The old implementation blocked it for up to
        // 1.2 s here; anything near that is the defect this step exists to catch.
        let enterProbe = MainThreadStallProbe()
        enterProbe.start()
        engine.enter(keeping: keep)
        let becameActive = await waitForFocusState(.active)
        let enterStall = enterProbe.stop()
        check(becameActive, "enter-not-active")
        let otherHidden = await waitHidden(other, true)
        let thirdHidden = await waitHidden(third, true)
        check(otherHidden && thirdHidden, "others-not-hidden")
        check(hiddenState(keep) == false, "keep-visible")
        let recordOther = record("B"), recordThird = record("C"), recordKeep = record("")
        check(recordOther?.ownership == .hidden, "record-ownership")
        check(recordThird?.ownership == .hidden, "record-ownership-third")
        check(recordKeep?.ownership == .notRequested, "record-keep-not-owned")
        check(engine.hiddenCount >= 2, "hidden-count")
        check(enterStall < 120, "enter-blocked-main-thread")
        notes.append("enterStallMs=\(String(format: "%.0f", enterStall))")

        // 2. The person hides the kept application. Leaving must not undo that.
        NSRunningApplication.runningApplications(withBundleIdentifier: keep).first?.hide()
        await waitHidden(keep, true)
        let leaveProbe = MainThreadStallProbe()
        leaveProbe.start()
        engine.leave(reason: "accept")
        let left = await waitForFocusState(.idle)
        let leaveStall = leaveProbe.stop()
        check(left, "leave-not-idle")
        let otherRestored = await waitHidden(other, false)
        let thirdRestored = await waitHidden(third, false)
        check(otherRestored && thirdRestored, "others-not-restored")
        check(hiddenState(keep) == true, "keep-stays-hidden")
        check(leaveStall < 120, "leave-blocked-main-thread")
        notes.append("leaveStallMs=\(String(format: "%.0f", leaveStall))")
        NSRunningApplication.runningApplications(withBundleIdentifier: keep).first?.unhide()
        await waitHidden(keep, false)

        // 3. A third application takes focus during the session; leaving must not steal it.
        engine.enter(keeping: keep)
        _ = await waitForFocusState(.active)
        // The user switching to a third application. `activate()` is refused for a
        // background caller, so this uses the same bring-to-front path the app bar uses.
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: third).first {
            _ = coordinator.windows.bringToFront(app)
        }
        let frontDeadline = Date().addingTimeInterval(6)
        while NSWorkspace.shared.frontmostApplication?.bundleIdentifier != third, Date() < frontDeadline {
            try? await Task.sleep(for: .milliseconds(120))
        }
        let frontBefore = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        engine.leave(reason: "accept")
        _ = await waitForFocusState(.idle)
        try? await Task.sleep(for: .milliseconds(500))
        let frontAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        check(frontBefore == third, "third-front-before")
        check(frontAfter == third, "no-focus-steal")

        // 4. An application that was already hidden is not ours to show.
        NSRunningApplication.runningApplications(withBundleIdentifier: other).first?.hide()
        await waitHidden(other, true)
        engine.enter(keeping: keep)
        _ = await waitForFocusState(.active)
        let preHidden = record("B")
        check(preHidden?.ownership == .notRequested, "prehidden-owned")
        engine.leave(reason: "accept")
        _ = await waitForFocusState(.idle)
        check(hiddenState(other) == true, "prehidden-shown")
        NSRunningApplication.runningApplications(withBundleIdentifier: other).first?.unhide()
        await waitHidden(other, false)

        // 5. The person shows an application we hid: ownership ends there.
        engine.enter(keeping: keep)
        _ = await waitForFocusState(.active)
        NSRunningApplication.runningApplications(withBundleIdentifier: other).first?.unhide()
        try? await Task.sleep(for: .milliseconds(600))
        let released = record("B")?.ownership
        check(released == .released, "user-show-not-released")
        engine.leave(reason: "accept")
        _ = await waitForFocusState(.idle)
        check(hiddenState(other) == false, "released-app-hidden-again")

        // 6. An explicitly refused hide is reported and never restored as if it had worked.
        engine.injectHideFailure(for: [other])
        engine.enter(keeping: keep)
        _ = await waitForFocusState(.active)
        let refused = record("B")
        check(refused?.ownership == .notRequested && refused?.hideReturned == false, "refused-misrecorded")
        engine.leave(reason: "accept")
        _ = await waitForFocusState(.idle)
        check(hiddenState(other) == false, "refused-touched")
        engine.injectHideFailure(for: [])

        check(!FileManager.default.fileExists(atPath: focusRecordURL.path), "record-left-behind")
        let dump = engine.debugDump
        report("focusflow", ok: ok,
               detail: "\(notes.joined(separator: " ")) hidden=\(engine.hiddenCount) dump=\(dump) fixtureB=\(fixtureState("B")) failed=\(failures.joined(separator: "+"))",
               code: ok ? "ok" : (failures.first ?? "failed"))
    }

    /// A hide that only takes effect after the observation deadline.
    ///
    /// The fixture blocks its own main thread, so the hide request is queued and applied
    /// when it wakes up — the request really was sent, it just is not visible yet. The
    /// engine must keep the record (ownership `requested`) and restore the application on
    /// the way out instead of treating the timeout as "nothing happened".
    func focusModeLateHide() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("focuslate", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "2"]),
              await launchFixture("B", ["--windows", "2", "--freeze-ms", "2600"]) else {
            report("focuslate", ok: false, detail: "fixtures missing", code: "fixture"); return
        }
        let keep = fixtureBundle(""), other = fixtureBundle("B")
        let engine = coordinator.focusMode
        engine.restrictTo(bundleIDs: [keep, other])
        // Freeze first, then enter: the hide lands during the block.
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("dev.local.DesktopHub.fixture.freeze"), object: nil, userInfo: nil, deliverImmediately: true)
        try? await Task.sleep(for: .milliseconds(150))
        engine.enter(keeping: keep)
        let active = await waitForFocusState(.active)
        let pendingAtEntry = record("B")?.ownership
        let visibleAtEntry = hiddenState(other) == true
        let pendingCount = engine.pendingHideCount
        // Wait past the freeze, then past the engine's own deadline.
        try? await Task.sleep(for: .milliseconds(3200))
        let hiddenLate = hiddenState(other) == true
        let dump = engine.debugDump
        engine.leave(reason: "accept")
        let left = await waitForFocusState(.idle)
        let restored = await waitHidden(other, false, timeout: 4)
        let recordGone = !FileManager.default.fileExists(atPath: focusRecordURL.path)
        let ok = active && pendingAtEntry == .requested && !visibleAtEntry && pendingCount >= 1
            && hiddenLate && left && restored && recordGone
        report("focuslate", ok: ok,
               detail: "active=\(active) pendingAtEntry=\(pendingAtEntry?.rawValue ?? "nil") visibleAtEntry=\(visibleAtEntry) pendingCount=\(pendingCount) hiddenLate=\(hiddenLate) left=\(left) restored=\(restored) recordGone=\(recordGone) fixtureB=\(fixtureState("B")) dump=\(dump)",
               code: !active ? "not-active" : (pendingAtEntry != .requested ? "timeout-treated-as-refusal" : (restored ? "ok" : "late-hide-stranded")))
    }

    /// The second (outcome) record write fails. The first one is already on disk, so
    /// entering must still work and the failure must be reported, not hidden.
    func focusModeRecordFailure() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("focusdisk", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "2"]), await launchFixture("B", ["--windows", "2"]) else {
            report("focusdisk", ok: false, detail: "fixtures missing", code: "fixture"); return
        }
        let keep = fixtureBundle(""), other = fixtureBundle("B")
        let engine = coordinator.focusMode
        engine.restrictTo(bundleIDs: [keep, other])
        RecoveryFaultInjection.shared.blockAfter("focus-mode.json", count: 1)
        engine.enter(keeping: keep)
        let active = await waitForFocusState(.active)
        let notice = state.notice ?? ""
        let persisted = RecoveryStore.load(FocusModeEngine.Snapshot.self, from: focusRecordURL)
        var phase = "absent"
        if case .stored(let value) = persisted { phase = value.phase.rawValue }
        engine.leave(reason: "accept")
        let left = await waitForFocusState(.idle)
        let restored = await waitHidden(other, false, timeout: 4)
        RecoveryFaultInjection.shared.block([])
        let recordGone = !FileManager.default.fileExists(atPath: focusRecordURL.path)
        let ok = active && phase == "preparing" && restored && left && recordGone
        report("focusdisk", ok: ok,
               detail: "active=\(active) recordPhase=\(phase) notice=\(notice.prefix(28)) left=\(left) restored=\(restored) recordGone=\(recordGone)",
               code: !active ? "not-active" : (phase == "preparing" ? "ok" : "phase2-not-detected"))
    }

    /// Enter focus mode with a hide still in flight, then die. The next launch has to
    /// restore an application that was `requested` but not yet confirmed.
    func focusModeCrash() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("focuscrash", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "2"]),
              await launchFixture("B", ["--windows", "2", "--freeze-ms", "3000"]) else {
            report("focuscrash", ok: false, detail: "fixtures missing", code: "fixture"); return
        }
        let keep = fixtureBundle(""), other = fixtureBundle("B")
        let engine = coordinator.focusMode
        engine.restrictTo(bundleIDs: [keep, other])
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("dev.local.DesktopHub.fixture.freeze"), object: nil, userInfo: nil, deliverImmediately: true)
        try? await Task.sleep(for: .milliseconds(150))
        engine.enter(keeping: keep)
        _ = await waitForFocusState(.active)
        let ownership = record("B")?.ownership
        let recordExists = FileManager.default.fileExists(atPath: focusRecordURL.path)
        PerfLog.mark("accept.focuscrash.ready",
                     "ownership=\(ownership?.rawValue ?? "nil") record=\(recordExists) visible=\(hiddenState(other) == true)")
        report("focuscrash", ok: ownership == .requested && recordExists,
               detail: "ownership=\(ownership?.rawValue ?? "nil") record=\(recordExists) visibleAtCrash=\(hiddenState(other) == true)",
               code: ownership == .requested ? "killed" : "setup-failed")
        try? await Task.sleep(for: .milliseconds(300))
        kill(getpid(), SIGKILL)
    }

    func focusModeCrashCheck() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("focuscrash", ok: false, detail: "no accessibility", code: "skipped"); return }
        let keep = fixtureBundle(""), other = fixtureBundle("B")
        // The recovery runs at launch; the hide may land after it starts, so wait for the
        // application to be visible rather than sampling once.
        let restored = await waitHidden(other, false, timeout: 15)
        let keepVisible = hiddenState(keep) == false
        let recordGone = !FileManager.default.fileExists(atPath: focusRecordURL.path)
        let dump = coordinator.focusMode.debugDump
        let ok = restored && keepVisible && recordGone
        report("focuscrash", ok: ok,
               detail: "otherHidden=\(hiddenState(other) ?? true) keepHidden=\(hiddenState(keep) ?? true) recordGone=\(recordGone) fixtureB=\(fixtureState("B")) dump=\(dump)",
               code: !restored ? "still-hidden" : (recordGone ? "ok" : "record-kept"))
    }

    /// Polls the panel's item count. Used by the close steps; a close is only "done" once
    /// the card is gone, so sampling once would measure the previous state.
    private func waitSwitcherCount(_ expected: Int, timeout: Double = 6) async -> (count: Int, ms: Double) {
        let started = CFAbsoluteTimeGetCurrent()
        var snapshot = coordinator.switcherSnapshot
        while snapshot.count != expected, CFAbsoluteTimeGetCurrent() - started < timeout {
            try? await Task.sleep(for: .milliseconds(30))
            snapshot = coordinator.switcherSnapshot
        }
        return (snapshot.count, (CFAbsoluteTimeGetCurrent() - started) * 1000)
    }

    /// The three close animation modes, measured the same way.
    ///
    /// The point is not "an animation exists": it is that each mode keeps the close
    /// responsive (no main-thread stall), that the dissolve really runs and then gets out
    /// of the way (no leftover overlay, no growth), and that a mode change is honoured.
    func closeAnimationModes() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("closeanim3", ok: false, detail: "no accessibility", code: "skipped"); return }
        var notes: [String] = []
        var failures: [String] = []
        var ok = true
        func check(_ condition: Bool, _ name: String) { if !condition { ok = false; failures.append(name) } }
        let original = state.preferences.switcherCloseAnimation
        defer { state.update { $0.switcherCloseAnimation = original } }

        for mode in ["none", "fade", "fragments"] {
            guard await launchFixture("", ["--windows", "5"]) else {
                report("closeanim3", ok: false, detail: "fixture missing", code: "fixture"); return
            }
            state.update { $0.switcherCloseAnimation = mode }
            await activateSelfForInteraction()
            let combo = state.shortcut(.switcher)
            postKey(CGKeyCode(combo.keyCode), flags: [.maskControl, .maskAlternate], down: true)
            postKey(CGKeyCode(combo.keyCode), flags: [.maskControl, .maskAlternate], down: false)
            try? await Task.sleep(for: .milliseconds(900))
            coordinator.setSwitcherFilterForAcceptance(fixtureBundle(""))
            try? await Task.sleep(for: .milliseconds(350))

            let before = ProcessMetrics.sample()
            var stalls: [Double] = []
            var removed: [Double] = []
            var sawOverlay = false
            for _ in 0..<3 {
                guard let target = windowsOf("").first else { break }
                coordinator.selectSwitcherCardForAcceptance(target.id)
                try? await Task.sleep(for: .milliseconds(120))
                let count = coordinator.switcherSnapshot.count
                let probe = MainThreadStallProbe()
                probe.start()
                postKey(13, flags: [.maskCommand], down: true)
                postKey(13, flags: [.maskCommand], down: false)
                // Watch the whole close, not one instant: the overlay starts on the key
                // press and is gone again in about a quarter of a second, so a single
                // sample can miss it.
                let started = CFAbsoluteTimeGetCurrent()
                let deadline = Date().addingTimeInterval(5)
                while Date() < deadline {
                    if CloseDissolveOverlay.shared.activeCount > 0 { sawOverlay = true }
                    if coordinator.switcherSnapshot.count == count - 1 { break }
                    try? await Task.sleep(for: .milliseconds(15))
                }
                stalls.append(probe.stop())
                removed.append((CFAbsoluteTimeGetCurrent() - started) * 1000)
            }
            // The overlay must be gone shortly after the animation budget, and the next
            // close must not be delayed by the previous fragments.
            try? await Task.sleep(for: .milliseconds(700))
            let leftover = CloseDissolveOverlay.shared.activeCount
            let after = ProcessMetrics.sample()
            let panelOpen = coordinator.switcherSnapshot.visible
            postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
            try? await Task.sleep(for: .milliseconds(300))

            let worstStall = stalls.max() ?? 0
            let worstRemoved = removed.max() ?? 0
            check(worstStall < 80, "\(mode)-stall")
            check(leftover == 0, "\(mode)-overlay-left")
            check(panelOpen, "\(mode)-panel-closed")
            if mode == "fragments" { check(sawOverlay, "fragments-not-shown") }
            notes.append("\(mode):closes=\(removed.count),stallMax=\(Int(worstStall))ms,remove=\(Int(worstRemoved))ms,overlay=\(sawOverlay ? 1 : 0),left=\(leftover),rss=\(before.rssMB)->\(after.rssMB)MB")
        }
        report("closeanim3", ok: ok,
               detail: notes.joined(separator: " ") + " failed=\(failures.joined(separator: "+"))",
               code: ok ? "ok" : (failures.first ?? "failed"))
    }

    // MARK: - Mouse close diagnosis

    /// Finds the card's close button through the accessibility tree of this very process
    /// and returns its screen rect (quartz), enabled flag and identifier match.
    ///
    /// The synthetic click in the previous round used a guessed offset from the card rect,
    /// which proves nothing about the button. This reads the real element, so the click is
    /// aimed at the control and a miss is a miss of the *product's* hit area.
    private func axCloseButton(for windowID: String) -> (frame: CGRect, enabled: Bool, found: Bool)? {
        let app = AXUIElementCreateApplication(getpid())
        AXUIElementSetMessagingTimeout(app, 0.4)
        guard let windows = axValue(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        let identifier = "switcher.close." + windowID
        func search(_ element: AXUIElement, depth: Int) -> (CGRect, Bool)? {
            if depth > 10 { return nil }
            let id = axValue(element, kAXIdentifierAttribute) as? String
            if id == identifier {
                let enabled = (axValue(element, kAXEnabledAttribute) as? Bool) ?? true
                if let frame = axFrame(element) { return (frame, enabled) }
            }
            guard let children = axValue(element, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
            for child in children {
                if let found = search(child, depth: depth + 1) { return found }
            }
            return nil
        }
        for window in windows {
            if let found = search(window, depth: 0) { return (found.0, found.1, true) }
        }
        return nil
    }

    /// Why this exists: "⌘W works" did not prove the close button works, and a guessed
    /// click offset did not prove it either. This presses the button with a real mouse
    /// event aimed at the element's own frame, while a local monitor records whether the
    /// app received the press at all.
    func mouseCloseDiagnostics() async {
        useMainDisplay()
        guard Permissions.accessibility else { report("mouseclose", ok: false, detail: "no accessibility", code: "skipped"); return }
        guard await launchFixture("", ["--windows", "4"]) else {
            report("mouseclose", ok: false, detail: "fixture missing", code: "fixture"); return
        }
        await activateSelfForInteraction()
        let combo = state.shortcut(.switcher)
        postKey(CGKeyCode(combo.keyCode), flags: [.maskControl, .maskAlternate], down: true)
        postKey(CGKeyCode(combo.keyCode), flags: [.maskControl, .maskAlternate], down: false)
        try? await Task.sleep(for: .milliseconds(900))
        coordinator.setSwitcherFilterForAcceptance(fixtureBundle(""))
        try? await Task.sleep(for: .milliseconds(400))

        var localEvents: [String] = []
        var globalEvents: [String] = []
        let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
            localEvents.append("\(event.type == .leftMouseDown ? "down" : "up")@\(Int(event.locationInWindow.x)),\(Int(event.locationInWindow.y))")
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
            globalEvents.append("\(event.type == .leftMouseDown ? "down" : "up")")
        }
        defer {
            if let local { NSEvent.removeMonitor(local) }
            if let global { NSEvent.removeMonitor(global) }
        }

        var notes: [String] = []
        var failures: [String] = []
        var ok = true
        func check(_ condition: Bool, _ name: String) { if !condition { ok = false; failures.append(name) } }

        // Ordinary card, then a selected one, then a hovered one — the button is only
        // enabled for the last two.
        for variant in ["selected", "hovered"] {
            guard let target = windowsOf("").first(where: { coordinator.switcherSnapshot.cardFrames[$0.id] != nil }) else { break }
            coordinator.selectSwitcherCardForAcceptance(variant == "selected" ? target.id : "")
            if variant == "hovered" {
                coordinator.selectSwitcherCardForAcceptance("")
                if let card = coordinator.switcherSnapshot.cardFrames[target.id] {
                    let height = NSScreen.screens.first?.frame.height ?? 0
                    hover(at: CGPoint(x: card.midX, y: height - card.midY))
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
            guard let button = axCloseButton(for: target.id) else {
                notes.append("\(variant):ax-missing")
                check(false, "\(variant)-ax-missing")
                continue
            }
            let countBefore = coordinator.switcherSnapshot.count
            let center = CGPoint(x: button.frame.midX, y: button.frame.midY)
            PerfLog.mark("accept.mouseclose.point",
                         "variant=\(variant) rect=\(Int(button.frame.minX)),\(Int(button.frame.minY)),\(Int(button.frame.width))x\(Int(button.frame.height)) click=\(Int(center.x)),\(Int(center.y)) enabled=\(button.enabled)")
            localEvents.removeAll(); globalEvents.removeAll()
            click(at: center)
            let outcome = await waitSwitcherCount(countBefore - 1, timeout: 5)
            let closed = outcome.count == countBefore - 1 && !windowsOf("").contains { $0.id == target.id }
            check(closed, "\(variant)-close")
            check(!localEvents.isEmpty, "\(variant)-no-local-event")
            notes.append("\(variant):enabled=\(button.enabled),local=\(localEvents.count),global=\(globalEvents.count),closed=\(closed),ms=\(Int(outcome.ms))")
        }
        let visible = coordinator.switcherSnapshot.visible
        postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
        try? await Task.sleep(for: .milliseconds(300))
        report("mouseclose", ok: ok,
               detail: "\(notes.joined(separator: " ")) panelOpen=\(visible) failures=\(failures.joined(separator: "+"))",
               code: ok ? "ok" : (failures.first ?? "failed"))
    }

    /// Captures the card region while the dissolve is running, so the effect can be
    /// reviewed as stills instead of being taken on faith.
    func dissolveFrames() async {
        useMainDisplay()
        guard Permissions.accessibility, Permissions.screen else {
            report("dissolve", ok: false, detail: "needs accessibility + screen", code: "skipped"); return
        }
        guard await launchFixture("", ["--windows", "4"]) else {
            report("dissolve", ok: false, detail: "fixture missing", code: "fixture"); return
        }
        state.update { $0.switcherCloseAnimation = "fragments" }
        await activateSelfForInteraction()
        let combo = state.shortcut(.switcher)
        postKey(CGKeyCode(combo.keyCode), flags: [.maskControl, .maskAlternate], down: true)
        postKey(CGKeyCode(combo.keyCode), flags: [.maskControl, .maskAlternate], down: false)
        try? await Task.sleep(for: .milliseconds(900))
        coordinator.setSwitcherFilterForAcceptance(fixtureBundle(""))
        try? await Task.sleep(for: .milliseconds(350))
        guard let target = windowsOf("").first,
              let card = coordinator.switcherSnapshot.cardFrames[target.id] else {
            report("dissolve", ok: false, detail: "no card frame", code: "skipped"); return
        }
        coordinator.selectSwitcherCardForAcceptance(target.id)
        try? await Task.sleep(for: .milliseconds(200))
        let folder = state.directory.appendingPathComponent("Captures")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        postKey(13, flags: [.maskCommand], down: true)
        postKey(13, flags: [.maskCommand], down: false)
        // Wait for the overlay (confirmation first), then take three stills while it runs.
        let start = Date()
        while CloseDissolveOverlay.shared.activeCount == 0, Date().timeIntervalSince(start) < 4 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        var saved: [String] = []
        for index in 0..<3 {
            if index > 0 { try? await Task.sleep(for: .milliseconds(70)) }
            if let image = await captureRegion(card, scale: 2),
               let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                let url = folder.appendingPathComponent("dissolve-\(index)-\(Int(Date().timeIntervalSince1970)).png")
                try? data.write(to: url)
                saved.append(url.lastPathComponent)
            }
        }
        postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
        report("dissolve", ok: saved.count == 3,
               detail: "frames=\(saved.joined(separator: ",")) card=\(Int(card.width))x\(Int(card.height))",
               code: saved.count == 3 ? "ok" : "capture-failed")
    }

    /// One screen region, via ScreenCaptureKit (the app already holds the permission).
    private func captureRegion(_ rect: CGRect, scale: CGFloat) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { return nil }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        let height = NSScreen.screens.first?.frame.height ?? rect.maxY
        let quartz = CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
        configuration.sourceRect = quartz
        configuration.width = Int(rect.width * scale)
        configuration.height = Int(rect.height * scale)
        configuration.showsCursor = false
        configuration.captureResolution = .best
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    // MARK: - Close feedback

    /// Real pointer and key input against the fixture, with a recording, for the close
    /// feedback: the card must leave only after the window is gone, the neighbours must
    /// take the gap, and a refused close must keep its card.
    func closeFeedback() async {
        guard Permissions.accessibility else { report("closeanim", ok: false, detail: "no accessibility", code: "skipped"); return }
        useMainDisplay()
        guard await launchFixture("", ["--windows", "5"]) else {
            report("closeanim", ok: false, detail: "fixture missing", code: "fixture"); return
        }
        let bundle = fixtureBundle("")
        let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.processIdentifier
        let folder = state.directory.appendingPathComponent("Captures")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recorder = AcceptanceDemoRecorder()
        do { try await recorder.start(to: folder, includedPID: pid) } catch { PerfLog.mark("accept.closeanim.record", "failed") }

        let combo = state.shortcut(.switcher)
        let control: CGEventFlags = [.maskControl, .maskAlternate]
        func open() {
            postKey(CGKeyCode(combo.keyCode), flags: control, down: true)
            postKey(CGKeyCode(combo.keyCode), flags: control, down: false)
        }
        func escape() {
            postKey(53, flags: [], down: true); postKey(53, flags: [], down: false)
        }
        func commandW() {
            postKey(13, flags: [.maskCommand], down: true)
            postKey(13, flags: [.maskCommand], down: false)
        }
        func waitCount(_ expected: Int, timeout: Double = 6) async -> (count: Int, ms: Double) {
            let started = CFAbsoluteTimeGetCurrent()
            var snapshot = coordinator.switcherSnapshot
            while snapshot.count != expected, CFAbsoluteTimeGetCurrent() - started < timeout {
                try? await Task.sleep(for: .milliseconds(30))
                snapshot = coordinator.switcherSnapshot
            }
            return (snapshot.count, (CFAbsoluteTimeGetCurrent() - started) * 1000)
        }

        // A launch initiated by `open` does not make us frontmost, and a panel that is
        // visible but not key receives no keystrokes at all.
        await activateSelfForInteraction()
        open()
        try? await Task.sleep(for: .milliseconds(900))
        coordinator.setSwitcherFilterForAcceptance(bundle)
        try? await Task.sleep(for: .milliseconds(400))
        var snapshot = coordinator.switcherSnapshot
        PerfLog.mark("accept.closeanim.stage", "open visible=\(snapshot.visible) filtered=\(snapshot.count) panel=\(Int(coordinator.switcherFrame.minX)),\(Int(coordinator.switcherFrame.minY)),\(Int(coordinator.switcherFrame.width))x\(Int(coordinator.switcherFrame.height)) cardFrames=\(snapshot.cardFrames.count)")
        guard snapshot.visible, snapshot.count == 5 else {
            escape(); _ = await recorder.stop()
            report("closeanim", ok: false, detail: "panel visible=\(snapshot.visible) filtered=\(snapshot.count)", code: "no-panel"); return
        }
        var notes: [String] = []
        var failures: [String] = []
        var ok = true
        func check(_ condition: Bool, _ name: String) { if !condition { ok = false; failures.append(name) } }

        // 1. The card's own close button. A synthetic click at a computed point is
        // fragile (the panel is borderless and the button only exists while the card is
        // selected), so this presses the button itself through the accessibility action —
        // the same action the click invokes.
        let closeButtonID = "switcher.close."
        var buttonClosed = false
        if let target = windowsOf("").first(where: { coordinator.switcherSnapshot.cardFrames[$0.id] != nil }) {
            let countBefore = coordinator.switcherSnapshot.count
            coordinator.selectSwitcherCardForAcceptance(target.id)
            try? await Task.sleep(for: .milliseconds(200))
            var pressed = (accessibilityElement(identifier: closeButtonID + target.id) as? NSAccessibilityProtocol)?
                .accessibilityPerformPress() ?? false
            if !pressed, let card = coordinator.switcherSnapshot.cardFrames[target.id] {
                // The accessibility element is not vended in-process on this system; fall
                // back to a real click on the card's trailing bottom corner.
                let height = NSScreen.screens.first?.frame.height ?? 0
                click(at: CGPoint(x: card.maxX - 22, y: height - (card.minY + 22)))
                pressed = true
            }
            let outcome = await waitCount(countBefore - 1)
            buttonClosed = pressed && outcome.count == countBefore - 1
                && !windowsOf("").contains { $0.id == target.id }
            notes.append("buttonMs=\(String(format: "%.0f", outcome.ms))")
        }
        check(buttonClosed, "close-button")

        // 2. Keyboard: ⌘W on a known window, measured request → card gone.
        var cmdwClosed = false
        if let target = windowsOf("").first {
            let countBefore = coordinator.switcherSnapshot.count
            coordinator.selectSwitcherCardForAcceptance(target.id)
            try? await Task.sleep(for: .milliseconds(120))
            commandW()
            let outcome = await waitCount(countBefore - 1)
            cmdwClosed = outcome.count == countBefore - 1 && !windowsOf("").contains { $0.id == target.id }
            check(cmdwClosed, "cmdw-close")
            notes.append("cmdwMs=\(String(format: "%.0f", outcome.ms))")
        }

        // 3. Rapid consecutive closes: no waiting between them except one frame.
        let afterRapidStart = coordinator.switcherSnapshot.count
        var rapidOK = true
        for _ in 0..<2 {
            guard let target = windowsOf("").first else { break }
            coordinator.selectSwitcherCardForAcceptance(target.id)
            try? await Task.sleep(for: .milliseconds(60))
            commandW()
            try? await Task.sleep(for: .milliseconds(200))
            if windowsOf("").contains(where: { $0.id == target.id }) { rapidOK = false }
        }
        // A close is only done after the window server confirms it; two presses 200 ms
        // apart are still in flight at that point, so wait for the count instead of
        // sampling it once.
        let afterRapid = await waitCount(max(0, afterRapidStart - 2), timeout: 8)
        check(rapidOK && afterRapid.count == max(0, afterRapidStart - 2), "rapid-close")
        notes.append("afterRapid=\(afterRapid.count)")

        // 4. The last card: close what is left one by one, then the panel must stay open
        // with its empty state (a different number of windows remains when the button step
        // above could not run, so the loop counts instead of assuming).
        var lastCount = afterRapid.count
        while lastCount > 0 {
            guard let target = windowsOf("").first else { break }
            coordinator.selectSwitcherCardForAcceptance(target.id)
            try? await Task.sleep(for: .milliseconds(120))
            commandW()
            let next = await waitCount(lastCount - 1)
            if next.count >= lastCount { break }
            lastCount = next.count
        }
        let empty = await waitCount(0)
        let stillOpen = coordinator.switcherSnapshot.visible
        check(empty.count == 0 && stillOpen, "last-window")
        let fixtureWindows = windowsOf("").count
        check(fixtureWindows == 0, "fixture-windows-gone")
        snapshot = coordinator.switcherSnapshot
        let selectionValid = snapshot.count == 0 || snapshot.selected != nil
        check(selectionValid, "selection-valid")
        escape()
        try? await Task.sleep(for: .milliseconds(300))
        let recording = await recorder.stop()

        // 5. A close the application refuses keeps the card and says so.
        PerfLog.mark("accept.closeanim.stage", "blocked-close")
        guard await launchFixture("B", ["--windows", "3", "--block-close"]) else {
            report("closeanim", ok: false, detail: "blocking fixture missing", code: "fixture"); return
        }
        await activateSelfForInteraction()
        open()
        try? await Task.sleep(for: .milliseconds(900))
        coordinator.setSwitcherFilterForAcceptance(fixtureBundle("B"))
        try? await Task.sleep(for: .milliseconds(400))
        let beforeBlocked = coordinator.switcherSnapshot
        guard let blocking = windowsOf("B").first(where: { $0.title == "Fixture 1" }) else {
            escape()
            report("closeanim", ok: false, detail: "blocking window not listed", code: "skipped"); return
        }
        coordinator.selectSwitcherCardForAcceptance(blocking.id)
        try? await Task.sleep(for: .milliseconds(150))
        commandW()
        try? await Task.sleep(for: .milliseconds(2000))
        let afterBlocked = coordinator.switcherSnapshot
        let stillThere = windowsOf("B").contains { $0.id == blocking.id }
        let cardKept = afterBlocked.count == beforeBlocked.count && afterBlocked.selected == blocking.id
        let hint = afterBlocked.closeHint ?? ""
        check(stillThere && cardKept && !hint.isEmpty, "blocked-close")
        escape()
        try? await Task.sleep(for: .milliseconds(300))
        report("closeanim", ok: ok,
               detail: "before=5 last=\(empty.count) notes=\(notes.joined(separator: " ")) panelOpen=\(stillOpen) blocked=stillThere\(stillThere),kept\(cardKept),hint\(!hint.isEmpty) recording=\(recording?.lastPathComponent ?? "none") failed=\(failures.joined(separator: "+"))",
               code: ok ? "ok" : (failures.first ?? "failed"))
    }

    /// Finds a SwiftUI accessibility element by identifier inside the app's windows.
    private func accessibilityElement(identifier: String, in object: Any? = nil) -> Any? {
        let root: Any? = object ?? NSApp.windows.first { $0.isVisible && $0 is KeyPanel }?.contentView
        guard let root else { return nil }
        if let element = root as? NSAccessibilityProtocol, element.accessibilityIdentifier() == identifier {
            return element
        }
        if let children = (root as? NSAccessibilityProtocol)?.accessibilityChildren() {
            for child in children {
                if let found = accessibilityElement(identifier: identifier, in: child) { return found }
            }
        }
        if let view = root as? NSView {
            for subview in view.subviews {
                if let found = accessibilityElement(identifier: identifier, in: subview) { return found }
            }
        }
        return nil
    }

    private func click(at point: CGPoint) {
        hover(at: point)
        usleep(180_000)
        for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: kind,
                                      mouseCursorPosition: point, mouseButton: .left) else { continue }
            event.post(tap: .cghidEventTap)
            usleep(60_000)
        }
    }
    private func hover(at point: CGPoint) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                  mouseCursorPosition: point, mouseButton: .left) else { return }
        event.post(tap: .cghidEventTap)
    }
}
