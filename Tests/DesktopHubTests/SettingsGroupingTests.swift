import XCTest
import SwiftUI
import AppKit
@testable import DesktopHub
import HubCore

/// The settings window is one rail of modules and one page per module, divided into sticky
/// theme headings. These tests hold that shape down: the groups a module had must still be
/// there, a group must still carry content now that it is no longer its own page, and aiming at
/// a group must actually move the page.
@MainActor
final class SettingsGroupingTests: XCTestCase {
    /// Every module's groups as they are today. Freezing the list is the point: merging the old
    /// sub-pages into one page must not quietly drop one, and a deliberate change has to update
    /// this table (and its search keywords) in the same commit.
    private static let expectedGroups: [HubModule: [String]] = [
        .dock: ["appearance", "interaction", "preview", "apps", "folders", "scenes"],
        .launcher: ["appearance", "browsing", "apps", "layout"],
        .switcher: ["list", "display", "behavior", "workspace"],
        .layout: ["rules", "snap", "titlebar"],
        .files: ["menu", "templates", "archive"],
        .capture: ["capture", "recognition", "history"],
        .recorder: ["recording", "video", "audio"],
        .mouse: ["scrolling"],
        .shelf: ["shelf"]
    ]

    private var dataDirectory: URL!
    private var displacedBenchFile: URL?

    override func setUp() {
        super.setUp()
        // A throwaway support folder: the coordinator reads preferences on init, and this must
        // never touch the person's own file.
        dataDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dh-settings-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        setenv("DESKTOPHUB_DATA_DIR", dataDirectory.path, 1)
        // `BenchConfig` consumes its one-shot file on first read and would delete a real one.
        let bench = BenchConfig.file
        if FileManager.default.fileExists(atPath: bench.path) {
            let aside = bench.appendingPathExtension("displaced-by-tests")
            try? FileManager.default.moveItem(at: bench, to: aside)
            displacedBenchFile = aside
        }
        _ = NSApplication.shared
    }

    override func tearDown() {
        if let displacedBenchFile { try? FileManager.default.moveItem(at: displacedBenchFile, to: BenchConfig.file) }
        displacedBenchFile = nil
        unsetenv("DESKTOPHUB_DATA_DIR")
        try? FileManager.default.removeItem(at: dataDirectory)
        super.tearDown()
    }

    private func makeCoordinator() -> HubCoordinator { HubCoordinator() }

    // MARK: Catalog

    func testEveryModuleKeepsTheGroupsItHad() {
        XCTAssertEqual(Set(Self.expectedGroups.keys), Set(HubModule.allCases))
        for module in HubModule.allCases {
            XCTAssertEqual(SettingsCatalog.pages(for: module).map(\.id), Self.expectedGroups[module],
                           "\(module.rawValue) changed its groups")
            for group in SettingsCatalog.pages(for: module) {
                XCTAssertFalse(group.zh.isEmpty, "\(module.rawValue)/\(group.id) has no Chinese title")
                XCTAssertFalse(group.en.isEmpty, "\(module.rawValue)/\(group.id) has no English title")
                XCTAssertFalse(group.keywords.isEmpty, "\(module.rawValue)/\(group.id) is unfindable by search")
            }
        }
    }

    /// `appearance` is the app bar's first group and the Launcher's first group; `apps` and
    /// `layout` repeat too. An entry that identifies itself by group id alone is a bug.
    func testGroupIdentityCarriesTheModuleWhenIdsRepeat() {
        let entries = SettingsCatalog.allGroups
        XCTAssertEqual(Set(entries.map(\.id.id)).count, entries.count, "two groups share an address")
        let repeated = Dictionary(grouping: entries, by: { $0.page.id }).filter { $0.value.count > 1 }
        XCTAssertFalse(repeated.isEmpty, "the duplicate this guards against has disappeared — re-check the test")
        XCTAssertEqual(repeated["appearance"]?.map(\.id.module).sorted { $0.rawValue < $1.rawValue }, [.dock, .launcher])
        XCTAssertEqual(SettingsCatalog.all.count, entries.count)
        // Same id, different modules, different heading — the search row has to say which.
        XCTAssertNotEqual(SettingsCatalog.page("appearance", in: .dock)?.zh,
                          SettingsCatalog.page("appearance", in: .launcher)?.zh)
    }

    func testSearchStillFindsTheGroupThatOwnsAnOption() {
        // The queries from the pre-merge catalog test, addressed through the new identity.
        let cases: [(HubModule, String, String)] = [
            (.dock, "不透明度", "appearance"),
            (.dock, "悬停", "interaction"),
            (.launcher, "触发角", "browsing"),
            (.layout, "吸附", "snap"),
            (.capture, "翻译", "recognition"),
            (.recorder, "麦克风", "audio"),
            (.files, "解压", "archive")
        ]
        for (module, query, group) in cases {
            let hits = SettingsCatalog.pages(for: module).filter { $0.matches(query) }.map(\.id)
            XCTAssertTrue(hits.contains(group), "\(module.rawValue) search for \(query) missed \(group), got \(hits)")
        }
    }

    // MARK: Keyboard arithmetic

    func testKeyboardStepsStopAtTheEndsInsteadOfWrapping() {
        // Down/right move on, up/left move back, and the ends are walls rather than a loop:
        // wrapping would look like a dropped keypress at the boundary.
        XCTAssertEqual(SettingsStep.next(keyCode: 125, current: 0, count: 3), 1)
        XCTAssertEqual(SettingsStep.next(keyCode: 125, current: 2, count: 3), nil)
        XCTAssertEqual(SettingsStep.next(keyCode: 126, current: 2, count: 3), 1)
        XCTAssertEqual(SettingsStep.next(keyCode: 126, current: 0, count: 3), nil)
        XCTAssertEqual(SettingsStep.next(keyCode: 124, current: 0, count: 9), 1)
        XCTAssertEqual(SettingsStep.next(keyCode: 123, current: 1, count: 9), 0)
        // A single-group module has nowhere to go, and an unhandled key is not ours.
        XCTAssertNil(SettingsStep.next(keyCode: 125, current: 0, count: 1))
        XCTAssertNil(SettingsStep.next(keyCode: 36, current: 0, count: 3))
        XCTAssertNil(SettingsStep.next(keyCode: 125, current: 5, count: 3))
    }

    // MARK: Rendering

    /// Each group still renders something. This is what catches a section that survived the
    /// catalog but lost its body when the page stopped switching on a single group.
    func testEveryGroupStillRendersContent() {
        let coordinator = makeCoordinator()
        for module in HubModule.allCases {
            for group in SettingsCatalog.pages(for: module) {
                let host = NSHostingView(rootView: AnyView(
                    moduleView(module, group.id, coordinator).frame(width: 620)
                ))
                host.frame = NSRect(x: 0, y: 0, width: 620, height: 40)
                host.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(host.fittingSize.height, 12,
                                     "\(module.rawValue)/\(group.id) renders an empty group")
            }
        }
    }

    /// Reaching for a group is a request even when the page is already on that group.
    ///
    /// The token is what lets a second search for the same word drop the page back onto the same
    /// heading instead of doing nothing.
    func testAimingAtAGroupIsANewRequestEvenForTheSameGroup() throws {
        let coordinator = makeCoordinator()
        coordinator.state.setEnabled(.dock, true)
        coordinator.route = .module(.dock)
        coordinator.reveal("interaction", in: .dock)
        XCTAssertEqual(coordinator.pageID(for: .dock), "interaction")
        let first = try XCTUnwrap(coordinator.reveal)
        XCTAssertEqual(first.group.group, "interaction")
        XCTAssertEqual(first.group.module, .dock)
        coordinator.reveal("interaction", in: .dock)
        XCTAssertNotEqual(try XCTUnwrap(coordinator.reveal).token, first.token, "the same group is still a new request")
    }

    /// The keyboard contract, fed real events instead of a rendered window.
    ///
    /// It is the same `handle` the event monitor calls: ⌥⌘↓/↑ walk the groups, the ends are walls
    /// rather than a wrap, and an arrow key without the modifiers is not ours.
    func testKeyboardStepsThroughGroupsWithoutWrapping() throws {
        let coordinator = makeCoordinator()
        let tracker = SettingsScrollTracker()
        coordinator.state.setEnabled(.dock, true)
        coordinator.route = .module(.dock)
        coordinator.selectPage(SettingsCatalog.firstGroup(.dock), in: .dock)
        XCTAssertEqual(coordinator.pageID(for: .dock), "appearance")

        XCTAssertTrue(SettingsKeyboard.handle(try key(125), coordinator: coordinator, tracker: tracker))
        XCTAssertEqual(coordinator.pageID(for: .dock), "interaction")
        XCTAssertTrue(SettingsKeyboard.handle(try key(126), coordinator: coordinator, tracker: tracker))
        XCTAssertEqual(coordinator.pageID(for: .dock), "appearance")

        // At the first group there is nowhere above to go, and wrapping to the last group would
        // be a surprise, so the key is consumed and the page stays.
        XCTAssertTrue(SettingsKeyboard.handle(try key(126), coordinator: coordinator, tracker: tracker))
        XCTAssertEqual(coordinator.pageID(for: .dock), "appearance")

        XCTAssertFalse(SettingsKeyboard.handle(try key(125, flags: []), coordinator: coordinator, tracker: tracker),
                       "an arrow key without ⌥⌘ belongs to the control that has focus")
        XCTAssertFalse(SettingsKeyboard.handle(try key(125, flags: [.command]), coordinator: coordinator, tracker: tracker))
    }

    /// The page's scroll view is the wide one; the rail's is 216 wide.
    private func detailScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.frame.width > 500 { return scroll }
        for child in view.subviews {
            if let found = detailScrollView(in: child) { return found }
        }
        return nil
    }

    /// Renders whole settings windows to PNG for a person to look at, and for pixel measurement.
    ///
    /// This is the isolated preview the work order asks for: a throwaway support folder, no
    /// `start()`, no global services, no visible window, no change to the running app. It writes
    /// only when `DESKTOPHUB_VERIFY_DIR` names a folder, so ordinary runs leave no files.
    func testRendersPagesForInspection() throws {
        guard let output = ProcessInfo.processInfo.environment["DESKTOPHUB_VERIFY_DIR"] else {
            throw XCTSkip("DESKTOPHUB_VERIFY_DIR is not set")
        }
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let coordinator = makeCoordinator()
        for module in HubModule.allCases { coordinator.state.setEnabled(module, true) }

        let pages: [(String, HubModule, Bool, Bool, CGFloat, CGFloat, String?)] = [
            ("dock", .dock, false, false, 980, 700, nil),
            ("launcher", .launcher, false, false, 980, 700, nil),
            ("dock-dark", .dock, true, false, 980, 700, nil),
            ("dock-english", .dock, false, true, 980, 700, nil),
            ("dock-small", .dock, false, false, 620, 440, nil),
            // What a search or ⌥⌘↓ lands on: the group at the top edge, heading included.
            ("dock-aimed", .dock, false, false, 980, 700, "preview")
        ]
        for (label, module, dark, english, width, height, aim) in pages {
            coordinator.state.update { $0.language = english ? "en" : "zh-Hans" }
            coordinator.route = .module(module)
            if let aim { coordinator.reveal(aim, in: module) }
            let host = NSHostingView(rootView: AnyView(
                DashboardView(coordinator: coordinator, state: coordinator.state)
            ))
            // Same shape as the real window: the content runs under a hidden title bar.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                  styleMask: [.titled, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = host
            if dark { window.appearance = NSAppearance(named: .darkAqua) }
            window.setFrame(NSRect(x: -4000, y: -4000, width: width, height: height), display: false)
            window.orderFrontRegardless()
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            pump(0.6)

            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("settings-\(label).png"))
            window.orderOut(nil)
        }

        // Aiming at a group has to move the page for real. The evidence is the page's own scroll
        // offset plus the heading the layout reports at the top edge — not the request itself.
        // A fresh coordinator: the one above carries the reveal that produced the aimed shot, and
        // a page that opens already scrolled cannot show whether it opened at the top.
        let aiming = makeCoordinator()
        aiming.state.setEnabled(.dock, true)
        aiming.route = .module(.dock)
        let tracker = SettingsScrollTracker()
        let aimed = NSHostingView(rootView: AnyView(
            DashboardView(coordinator: aiming, state: aiming.state, tracker: tracker)
        ))
        let aimedWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 700),
                                   styleMask: [.titled, .fullSizeContentView],
                                   backing: .buffered, defer: false)
        aimedWindow.titlebarAppearsTransparent = true
        aimedWindow.titleVisibility = .hidden
        aimedWindow.contentView = aimed
        aimedWindow.setFrame(NSRect(x: -4000, y: -4000, width: 980, height: 700), display: false)
        aimedWindow.orderFrontRegardless()
        defer { aimedWindow.orderOut(nil) }
        aimed.frame = NSRect(x: 0, y: 0, width: 980, height: 700)
        aimedWindow.layoutIfNeeded()
        aimed.layoutSubtreeIfNeeded()
        pump(0.6)

        let page = try XCTUnwrap(detailScrollView(in: aimed), "the page has no scroll view")
        let expectedTop = -page.contentInsets.top
        XCTAssertEqual(page.contentView.bounds.origin.y, expectedTop, accuracy: 2, "the page did not open at the top")
        var offsets: [String: CGFloat] = [:]
        for group in ["appearance", "interaction", "preview", "scenes"] {
            aiming.reveal(group, in: .dock)
            // The last group is exempt from the heading check: the page cannot put it at the top,
            // because there is nothing below it to fill the viewport.
            if group != "scenes" {
                XCTAssertTrue(settle { tracker.group(in: .dock) == group },
                              "aiming at \(group) left the page showing \(tracker.group(in: .dock) ?? "nothing")")
            }
            _ = settle(0.2) { false }
            offsets[group] = page.contentView.bounds.origin.y
            let shot = try XCTUnwrap(aimed.bitmapImageRepForCachingDisplay(in: aimed.bounds))
            aimed.cacheDisplay(in: aimed.bounds, to: shot)
            let png = try XCTUnwrap(shot.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("settings-dock-to-\(group).png"))
        }
        let appearance = try XCTUnwrap(offsets["appearance"])
        let interaction = try XCTUnwrap(offsets["interaction"])
        let preview = try XCTUnwrap(offsets["preview"])
        let scenes = try XCTUnwrap(offsets["scenes"])
        XCTAssertGreaterThan(interaction, appearance + 40, "aiming at the second group barely moved")
        XCTAssertGreaterThan(preview, interaction + 40, "aiming at the third group did not go further")
        XCTAssertGreaterThan(scenes, preview + 40, "aiming at the last group did not go further")

        // Also render Overview (Light + Dark) and the redesigned Glide3-style Window Switcher
        // so visual inspection covers every redesigned surface.
        // SwiftPM runs these views in a test host without the app bundle.
        let previousIcon = NSApp.applicationIconImage
        defer { NSApp.applicationIconImage = previousIcon }
        if let path = ProcessInfo.processInfo.environment["WISP_VERIFY_ICON"] {
            NSApp.applicationIconImage = try XCTUnwrap(NSImage(contentsOfFile: path))
        }
        let overviews: [(String, Bool, String, CGFloat, CGFloat)] = [
            ("overview", false, "zh-Hans", 1020, 900),
            ("overview-dark", true, "zh-Hans", 1020, 900),
            ("overview-en", false, "en", 1020, 900),
            ("overview-en-small", true, "en", 620, 440),
            ("overview-small", false, "zh-Hans", 620, 440)
        ]
        for (label, dark, language, width, height) in overviews {
            coordinator.state.update { $0.language = language }
            coordinator.route = .overview
            let host = NSHostingView(rootView: AnyView(
                DashboardView(coordinator: coordinator, state: coordinator.state)
            ))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                  styleMask: [.titled, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = host
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setFrame(NSRect(x: -4000, y: -4000, width: width, height: height), display: false)
            window.orderFrontRegardless()
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            pump(0.5)
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("settings-\(label).png"))
            window.orderOut(nil)
        }

        // Render the redesigned Window Switcher with realistic sample windows.
        let switcherModel = SwitcherModel()
        let finderURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        let safariURL = URL(fileURLWithPath: "/Applications/Safari.app")
        let notesURL = URL(fileURLWithPath: "/System/Applications/Notes.app")
        let settingsURL = URL(fileURLWithPath: "/System/Applications/System Settings.app")
        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let samples: [(String, String, String, URL, String)] = [
            ("w1", "Safari", "com.apple.Safari", safariURL, "Wisp — GitHub"),
            ("w2", "Safari", "com.apple.Safari", safariURL, "Apple Human Interface Guidelines — Liquid Glass"),
            ("w3", "Finder", "com.apple.finder", finderURL, "Wisp — Sources"),
            ("w4", "Notes", "com.apple.Notes", notesURL, "Wisp UI 改版清单"),
            ("w5", "Terminal", "com.apple.Terminal", terminalURL, "swift build -c release — zsh"),
            ("w6", "System Settings", "com.apple.systempreferences", settingsURL, "外观与液态玻璃"),
            ("w7", "Safari", "com.apple.Safari", safariURL, "OSS 管理控制台 - 内存用量"),
            ("w8", "Notes", "com.apple.Notes", notesURL, "发布前检查项")
        ]
        let mockWindows = samples.enumerated().map { idx, item in
            HubWindow(id: item.0, pid: pid_t(100 + idx), appName: item.1, bundleID: item.2,
                      appURL: item.3, title: item.4,
                      element: AXUIElementCreateApplication(pid_t(100 + idx)),
                      frame: CGRect(x: 0, y: 0, width: 1280, height: 800),
                      minimized: idx == 6, hidden: false, windowID: nil)
        }
        coordinator.state.update { $0.previews = true; $0.switcherGroupsApps = true; $0.switcherNumberKeys = true }
        switcherModel.prepare(mockWindows)
        switcherModel.select(1)
        for (label, dark) in [("switcher-light", false), ("switcher-dark", true)] {
            let switcherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 660),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
            switcherWindow.isOpaque = false
            switcherWindow.backgroundColor = .clear
            switcherWindow.hasShadow = false
            switcherWindow.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let switcherHost = NSHostingView(rootView: AnyView(
                ZStack {
                    LinearGradient(
                        colors: dark
                            ? [Color(red: 0.14, green: 0.24, blue: 0.44), Color(red: 0.08, green: 0.12, blue: 0.22)]
                            : [Color(red: 0.78, green: 0.87, blue: 0.98), Color(red: 0.90, green: 0.86, blue: 0.96)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                    WindowSwitcherView(coordinator: coordinator, state: coordinator.state, model: switcherModel,
                                       hostWindow: switcherWindow, dismiss: { _ in })
                }
            ))
            switcherWindow.contentView = switcherHost
            switcherWindow.setFrame(NSRect(x: -4000, y: -4000, width: 1120, height: 660), display: false)
            switcherWindow.orderFrontRegardless()
            switcherHost.frame = NSRect(x: 0, y: 0, width: 1120, height: 660)
            switcherWindow.layoutIfNeeded()
            switcherHost.layoutSubtreeIfNeeded()
            pump(0.5)
            let swRep = try XCTUnwrap(switcherHost.bitmapImageRepForCachingDisplay(in: switcherHost.bounds))
            switcherHost.cacheDisplay(in: switcherHost.bounds, to: swRep)
            let swPng = try XCTUnwrap(swRep.representation(using: .png, properties: [:]))
            try swPng.write(to: folder.appendingPathComponent("\(label).png"))
            switcherWindow.orderOut(nil)
        }
    }

    private func key(_ code: UInt16, flags: NSEvent.ModifierFlags = [.command, .option]) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                       timestamp: 0, windowNumber: 0, context: nil,
                                       characters: "", charactersIgnoringModifiers: "",
                                       isARepeat: false, keyCode: code))
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Runs the loop until `condition` holds, so an assertion never depends on the suite's speed.
    @discardableResult
    private func settle(_ timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    @ViewBuilder
    private func moduleView(_ module: HubModule, _ page: String, _ coordinator: HubCoordinator) -> some View {
        let state = coordinator.state
        switch module {
        case .dock: DockSettingsView(coordinator: coordinator, state: state, page: page)
        case .launcher: LauncherSettingsView(coordinator: coordinator, state: state, page: page)
        case .switcher: SwitcherSettingsView(coordinator: coordinator, state: state, page: page)
        case .layout: LayoutSettingsView(coordinator: coordinator, state: state, page: page)
        case .capture: CaptureSettingsView(coordinator: coordinator, state: state, page: page)
        case .recorder: RecorderSettingsView(coordinator: coordinator, state: state, page: page)
        case .files: FilesSettingsView(coordinator: coordinator, state: state, page: page)
        case .mouse: MouseSettingsView(coordinator: coordinator, state: state, page: page)
        case .shelf: ShelfSettingsView(coordinator: coordinator, state: state, page: page)
        }
    }
}
