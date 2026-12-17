import AppKit
import HubCore
import OSLog

struct SystemDockImportResult: Sendable {
    var items: [DockItem]
    var apps: [InstalledApp]
    var skipped: Int
}

enum SystemDockImportReader {
    enum ImportError: LocalizedError {
        case empty
        var errorDescription: String? { "No supported items were found in the system Dock." }
    }
    /// Read-only: never replace the Dock domain or reload the system process.
    static func read() throws -> SystemDockImportResult {
        let domain = "com.apple.dock" as CFString
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        var root: [String: Any] = [:]
        for key in ["persistent-apps", "persistent-others"] {
            if let value = CFPreferencesCopyValue(key as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) { root[key] = value }
        }
        let layout = try SystemDockLayout.decode(root)
        var items: [DockItem] = [], apps: [InstalledApp] = [], seen = Set<String>(), skipped = layout.skipped
        func appendApp(_ url: URL, label: String) {
            guard FileManager.default.fileExists(atPath: url.path), let bundle = Bundle(url: url) else { skipped += 1; return }
            let id = bundle.bundleIdentifier ?? url.path
            // Launchpad is already the bar's own grid button. Everything else the system Dock
            // pins, including this app, stays in the same place.
            guard !["com.apple.launchpad.launcher", "com.apple.Apps"].contains(id),
                  url.path != "/System/Applications/Apps.app", url.path != "/System/Applications/Launchpad.app" else { return }
            guard seen.insert("app:" + id).inserted else { return }
            items.append(DockItem(app: id))
            apps.append(InstalledApp(id: id, name: label, url: url))
        }
        // Finder is an implicit Dock tile and is normally absent from the plist.
        appendApp(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"), label: "Finder")
        let implicitCount = items.count
        for tile in layout.tiles {
            switch tile.kind {
            case .app: if let url = tile.url { appendApp(url, label: tile.label) }
            case .folder:
                guard let url = tile.url, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { skipped += 1; continue }
                let item = DockItem(stack: url.path)
                if seen.insert(item.id).inserted { items.append(item) }
            case .spacer(let spacer): items.append(DockItem(spacer: spacer))
            }
        }
        guard items.count > implicitCount else { throw ImportError.empty }
        return SystemDockImportResult(items: items, apps: apps, skipped: skipped)
    }
}

@MainActor final class SystemDockImportController {
    private let state: HubState
    private var task: Task<Void, Never>?
    private var mirrorTask: Task<Void, Never>?
    private var mirroring = false
    private var mirrorReading = false
    private var mirrorAgainAfter: Int?
    private var mirrorFailures = 0
    private var generation = UUID()
    private let reader: @Sendable () throws -> SystemDockImportResult
    /// True while the user is dragging a tile, so a Dock notification cannot replace the row mid-gesture.
    var isInteracting: () -> Bool = { false }
    init(state: HubState, reader: @escaping @Sendable () throws -> SystemDockImportResult = { try SystemDockImportReader.read() }) { self.state = state; self.reader = reader }
    /// Follow persistent Dock tiles. Running apps stay on the separate live path.
    func startMirroring() {
        guard state.preferences.dockMirrorsSystemDock, !mirroring else { return }
        mirroring = true
        mirrorFailures = 0
        scheduleMirror(after: 0)
    }
    func stopMirroring() {
        mirroring = false
        mirrorFailures = 0
        mirrorAgainAfter = nil
        mirrorTask?.cancel()
        mirrorTask = nil
    }
    /// Coalesce the burst of `com.apple.dock.prefchanged` that one Dock edit produces.
    func scheduleMirror() {
        mirrorFailures = 0
        scheduleMirror(after: 200)
    }
    private func scheduleMirror(after milliseconds: Int) {
        guard mirroring, state.preferences.dockMirrorsSystemDock else { return }
        // Hiding the system Dock restarts it and posts a burst of preference
        // notifications. Cancelling the read that is already in flight threw away a
        // good snapshot; the retries then ran while the plist was unreadable and the
        // bar stayed on the old row.
        if mirrorReading {
            mirrorAgainAfter = max(mirrorAgainAfter ?? 0, milliseconds)
            return
        }
        let task = Task { [weak self] in
            if milliseconds > 0 { try? await Task.sleep(for: .milliseconds(milliseconds)) }
            guard let self, !Task.isCancelled else { return }
            if self.isInteracting() {
                self.scheduleMirror()
                return
            }
            await self.applyMirror()
        }
        let previous = mirrorTask
        mirrorTask = task
        if previous != task { previous?.cancel() }
    }
    func applyMirror() async {
        guard state.preferences.dockMirrorsSystemDock, !isInteracting(), !mirrorReading else { return }
        mirrorReading = true
        defer {
            mirrorReading = false
            if let delay = mirrorAgainAfter {
                mirrorAgainAfter = nil
                scheduleMirror(after: delay)
            }
        }
        let reader = reader
        do {
            let result = try await Task.detached(priority: .utility) { try reader() }.value
            guard state.preferences.dockMirrorsSystemDock, !isInteracting() else { return }
            mirrorFailures = 0
            let current = state.preferences.dockItems
            let incoming = DockLayout.reconcilingSpacers(result.items, keeping: current)
            let changed = DockLayout.signature(incoming) != DockLayout.signature(current)
            let linkedToScene = state.preferences.activeDockSceneID != nil
            guard changed || !state.preferences.dockMirrorBaselineSaved || linkedToScene else { return }
            state.registerApps(result.apps)
            let backupName = state.text("原有排列", "Previous layout")
            let apps = DockLayout.appIDs(incoming).count
            let folders = DockLayout.stackPaths(incoming).count
            var savedBackup = false
            state.update { p in
                let currentSignature = DockLayout.signature(p.dockItems)
                if !p.dockMirrorBaselineSaved {
                    let alreadyKept = p.dockScenes.contains { DockLayout.signature($0.items) == currentSignature }
                    if changed, !alreadyKept, p.dockScenes.count < 20 {
                        p.dockScenes.append(DockScene(name: backupName, items: p.dockItems, appOrder: p.dockAppOrder, itemOrder: p.dockItemOrder))
                        savedBackup = true
                    }
                    p.dockMirrorBaselineSaved = true
                }
                guard changed else {
                    // The row already matches. Drop the scene link anyway: the next scene
                    // switch saves the current row into the active scene, which would
                    // replace a kept arrangement with the system Dock.
                    p.activeDockSceneID = nil
                    return
                }
                p.activeDockSceneID = nil
                p.dockItems = incoming
                p.dockAppOrder = DockLayout.appIDs(incoming)
                p.dockItemOrder = incoming.map(\.id)
                p.dockInitialLayoutResolved = true
            }
            if changed {
                state.systemDockImportMessage = state.text("已跟随系统程序坞：\(apps) 个应用、\(folders) 个文件夹。", "Following the system Dock: \(apps) apps and \(folders) folders.")
                if savedBackup { state.systemDockImportMessage? += state.text(" 原有排列已留在场景里。", " The previous layout was kept as a scene.") }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, mirroring, state.preferences.dockMirrorsSystemDock else { return }
            // Hiding the system Dock restarts it, and the plist can be unreadable for a
            // moment. One swallowed failure used to leave the bar on the old row forever.
            Logger(subsystem: "dev.local.DesktopHub", category: "DockMirror").error("read failed: \(String(describing: error), privacy: .public)")
            mirrorFailures += 1
            if mirrorFailures < 8 {
                scheduleMirror(after: min(1600, 200 * mirrorFailures))
            } else if mirrorFailures == 8 {
                // The fast retries can all land while Dock is still restarting.
                scheduleMirror(after: 3000)
            } else {
                state.systemDockImportMessage = state.text("暂时读不到系统程序坞，应用栏仍保持上一次的排列。", "The system Dock could not be read. The bar is still showing its previous layout.")
            }
        }
    }
    func initializeIfNeeded() {
        guard !state.preferences.dockInitialLayoutResolved else { return }
        let p = state.preferences
        // Existing custom arrangements are never silently replaced on upgrade.
        guard p.dockItems == HubPreferences.defaultDockItems, p.dockItemOrder.isEmpty, p.dockAppOrder.isEmpty, p.dockScenes.isEmpty else {
            state.update { $0.dockInitialLayoutResolved = true }; return
        }
        importLayout(asNewScene: false)
    }
    @discardableResult func importLayout(asNewScene: Bool = true) -> Task<Void, Never>? {
        guard task == nil else { return task }
        guard !asNewScene || state.preferences.dockScenes.count < 20 else {
            state.systemDockImportMessage = state.text("场景已满，请先移除一个场景后再导入。", "Remove a scene before importing another."); return nil
        }
        let original = state.preferences, token = UUID(), reader = reader
        generation = token
        state.systemDockImportBusy = true; state.systemDockImportMessage = nil
        task = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == token { self.task = nil; self.state.systemDockImportBusy = false } }
            do {
                let result = try await Task.detached(priority: .utility) { try reader() }.value
                guard !Task.isCancelled else { return }
                let p = self.state.preferences
                guard p.dockItems == original.dockItems, p.dockItemOrder == original.dockItemOrder,
                      p.dockAppOrder == original.dockAppOrder, p.dockScenes == original.dockScenes,
                      p.activeDockSceneID == original.activeDockSceneID else {
                    self.state.systemDockImportMessage = self.state.text("排列已发生变化，请重新导入。", "The arrangement changed. Import again."); return
                }
                self.state.registerApps(result.apps)
                self.state.update { p in
                    if asNewScene { p.createDockScene(name: self.state.text("系统 Dock", "System Dock"), originalName: self.state.text("原有排列", "Previous layout")) }
                    p.dockItems = result.items
                    p.dockAppOrder = DockLayout.appIDs(result.items); p.dockItemOrder = result.items.map(\.id)
                    p.dockInitialLayoutResolved = true
                }
                let apps = DockLayout.appIDs(result.items).count, folders = DockLayout.stackPaths(result.items).count
                self.state.systemDockImportMessage = self.state.text("已导入 \(apps) 个应用、\(folders) 个文件夹。", "Imported \(apps) apps and \(folders) folders.")
                if result.skipped > 0 { self.state.systemDockImportMessage? += self.state.text("已跳过 \(result.skipped) 个失效或暂不支持的项目。", " Skipped \(result.skipped) missing or unsupported items.") }
            } catch {
                guard !Task.isCancelled else { return }
                // Do not retry on every unrelated setting change.
                if !asNewScene { self.state.update { $0.dockInitialLayoutResolved = true } }
                self.state.systemDockImportMessage = self.state.text("无法读取系统 Dock 排列，已保留当前排列。你可以稍后重新导入。", "Could not read the system Dock. Your current layout was kept; try importing again later.")
            }
        }
        return task
    }
    func stop() { generation = UUID(); task?.cancel(); task = nil; stopMirroring(); state.systemDockImportBusy = false }
}
