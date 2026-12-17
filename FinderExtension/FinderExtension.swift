import Cocoa
import FinderSync
import OSLog

@objc(FinderExtension)
final class FinderExtension: FIFinderSync {
    private var enabled = false
    private var english = false
    private var urls: [URL] = []
    private var directory: URL?
    private var commandToken = ""
    /// New-file types chosen in the host app. The extension is sandboxed, so it
    /// receives them by broadcast rather than reading the preferences file.
    private var templates: [FileTemplate] = FileTemplateCatalog.fallback
    /// Tags at or above this value address a template rather than a fixed action.
    private let templateTagBase = 1000
    override init() {
        super.init()
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(stateChanged(_:)), name: .init("dev.local.DesktopHub.finder.state"), object: nil)
        DistributedNotificationCenter.default().postNotificationName(.init("dev.local.DesktopHub.finder.query"), object: nil, userInfo: nil, deliverImmediately: true)
    }
    @objc private func stateChanged(_ note: Notification) {
        let parts = (note.object as? String ?? "").split(separator: "|")
        enabled = parts.first == "1"; english = parts.count > 1 && parts[1] == "en"
        commandToken = parts.count > 2 ? String(parts[2]) : ""
        if let payload = note.userInfo?["templates"] as? String, let data = payload.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([FileTemplate].self, from: data), !decoded.isEmpty {
            templates = decoded
        } else {
            templates = FileTemplateCatalog.fallback
        }
    }
    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard enabled else { return nil }
        let controller = FIFinderSyncController.default()
        directory = controller.targetedURL()
        // Container menus must not operate on Finder's previous file selection.
        urls = menuKind == .contextualMenuForContainer ? [] : (controller.selectedItemURLs() ?? [])
        if urls.count == 1, (try? urls[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { directory = urls[0] }
        if directory == nil { directory = urls.first?.deletingLastPathComponent() }
        guard directory != nil else { return nil }
        let archive = urls.count == 1 && ["zip", "zipx", "7z", "rar", "tar", "gz", "tgz", "bz2", "tbz2", "xz", "txz", "lzma", "zst", "cab", "iso", "cpio"].contains(urls[0].pathExtension.lowercased())
        let menu = NSMenu()
        var lastGroup = -1
        for action in FinderFileAction.available(hasSelection: !urls.isEmpty, archive: archive) {
            if action == .newFile { menu.addItem(newFileItem()) }
            else {
                if action.group != lastGroup, !menu.items.isEmpty { menu.addItem(.separator()) }
                menu.addItem(item(action))
            }
            lastGroup = action.group
        }
        return menu
    }
    private func text(_ zh: String, _ en: String) -> String { english ? en : zh }
    private func newFileItem() -> NSMenuItem {
        let item = NSMenuItem(title: text("新建文件", "New file"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: FinderFileAction.newFile.symbol, accessibilityDescription: nil)
        let submenu = NSMenu()
        for (index, template) in templates.enumerated() {
            let entry = NSMenuItem(title: template.title(english: english), action: #selector(performAction(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = templateTagBase + index
            entry.image = NSImage(systemSymbolName: template.symbol, accessibilityDescription: nil)
            entry.isEnabled = !commandToken.isEmpty
            submenu.addItem(entry)
        }
        item.submenu = submenu
        return item
    }
    private func item(_ action: FinderFileAction) -> NSMenuItem {
        let titles: [FinderFileAction: (String, String)] = [
            .newFile: ("新建文件", "New file"),
            .terminal: ("在此打开终端", "Open Terminal here"), .reveal: ("在访达中打开位置", "Open location in Finder"),
            .copyPaths: ("复制路径", "Copy paths"), .copyNames: ("复制文件名", "Copy file names"),
            .copyFileURLs: ("复制文件 URL", "Copy file URLs"), .copyTo: ("复制到…", "Copy to…"), .moveTo: ("移动到…", "Move to…"),
            .extractHere: ("解压到当前文件夹", "Extract here"), .extractTo: ("解压到…", "Extract to…"),
            .review: ("更多文件工具…", "More file tools…"), .compress: (urls.isEmpty ? "压缩当前文件夹…" : "压缩为 ZIP…", urls.isEmpty ? "Compress this folder…" : "Compress as ZIP…")
        ]
        let title = titles[action]!
        let item = NSMenuItem(title: text(title.0, title.1), action: #selector(performAction(_:)), keyEquivalent: "")
        item.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
        // Finder reconstructs menu items across the extension boundary; use its supported tag.
        item.target = self; item.tag = FinderFileAction.allCases.firstIndex(of: action)! + 1
        item.isEnabled = !commandToken.isEmpty || [.copyPaths, .copyNames, .copyFileURLs].contains(action)
        return item
    }
    @objc private func performAction(_ sender: NSMenuItem) {
        Logger(subsystem: "dev.local.DesktopHub", category: "Finder").info("Context action tag: \(sender.tag)")
        var components = URLComponents(); components.scheme = "desktophub"; components.host = "files"
        components.queryItems = urls.map { URLQueryItem(name: "path", value: $0.path) }
        if let directory { components.queryItems?.append(URLQueryItem(name: "directory", value: directory.path)) }
        if sender.tag >= templateTagBase {
            let index = sender.tag - templateTagBase
            guard templates.indices.contains(index) else { return }
            components.queryItems?.append(URLQueryItem(name: "action", value: FinderFileAction.newFile.rawValue))
            components.queryItems?.append(URLQueryItem(name: "ext", value: templates[index].id))
        } else {
            guard FinderFileAction.allCases.indices.contains(sender.tag - 1) else { return }
            let action = FinderFileAction.allCases[sender.tag - 1]
            if [.copyPaths, .copyNames, .copyFileURLs].contains(action) {
                let targets = urls.isEmpty ? directory.map { [$0] } ?? [] : urls
                let values = targets.map { action == .copyNames ? $0.lastPathComponent : action == .copyFileURLs ? $0.absoluteString : $0.path }
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(values.joined(separator: "\n"), forType: .string)
                return
            }
            components.queryItems?.append(URLQueryItem(name: "action", value: action.rawValue))
        }
        components.queryItems?.append(URLQueryItem(name: "token", value: commandToken))
        if let url = components.url {
            let host = Bundle(for: FinderExtension.self).bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            NSWorkspace.shared.open([url], withApplicationAt: host, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error { Logger(subsystem: "dev.local.DesktopHub", category: "Finder").error("Host open failed: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }
}
