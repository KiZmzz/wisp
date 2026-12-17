import AppKit
import FinderSync
import HubCore
import UniformTypeIdentifiers

@MainActor
final class FileService: ObservableObject {
    let state: HubState
    @Published var selection: [URL] = []
    @Published var folder: URL?
    @Published var busy = false
    private var observer: NSObjectProtocol?
    let commandToken = UUID().uuidString + UUID().uuidString
    init(state: HubState) { self.state = state }
    func start() {
        if observer == nil {
            observer = DistributedNotificationCenter.default().addObserver(forName: .init("dev.local.DesktopHub.finder.query"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.broadcast() }
            }
        }
        broadcast()
    }
    func broadcast() {
        let value = "\(state.enabled(.files) ? "1" : "0")|\(state.english ? "en" : "zh-Hans")|\(commandToken)"
        // The extension is sandboxed and cannot read our preferences file, so the
        // chosen new-file types travel with the broadcast.
        let templates = (try? JSONEncoder().encode(state.preferences.enabledFileTemplates))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        DistributedNotificationCenter.default().postNotificationName(.init("dev.local.DesktopHub.finder.state"), object: value, userInfo: ["templates": templates], deliverImmediately: true)
    }
    func stop() { broadcast(); selection = []; folder = nil }
    func choose() {
        guard state.enabled(.files) else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { setSelection(panel.urls) }
    }
    func setSelection(_ urls: [URL]) {
        selection = urls.filter { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }
        if let first = selection.first {
            folder = (try? first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? first : first.deletingLastPathComponent()
        }
    }
    /// External URLs only populate a review UI. File writes require a separate button click.
    func receive(_ url: URL) -> Bool {
        guard state.enabled(.files), url.scheme == "desktophub", url.host == "files",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let paths = components.queryItems?.filter { $0.name == "path" }.compactMap(\.value) ?? []
        guard !paths.isEmpty, paths.count <= 500, paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else { return false }
        setSelection(paths.map { URL(fileURLWithPath: $0) })
        if let directory = components.queryItems?.first(where: { $0.name == "directory" })?.value, directory.hasPrefix("/") { folder = URL(fileURLWithPath: directory) }
        return true
    }
    func copyPaths(namesOnly: Bool = false) {
        guard state.enabled(.files) else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(selection.map { namesOnly ? $0.lastPathComponent : $0.path }.joined(separator: "\n"), forType: .string)
    }
    func perform(_ request: FinderFileRequest) {
        guard state.enabled(.files), !busy,
              (try? request.directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return }
        setSelection(request.selection); folder = request.directory
        switch request.action {
        case .newFile: createFile(templateID: request.fileExtension ?? "txt")
        case .terminal: openTerminal()
        case .copyTo: transfer(move: false)
        case .moveTo: transfer(move: true)
        case .compress: compress()
        case .copyPaths: copyPaths()
        case .copyNames: copyPaths(namesOnly: true)
        case .copyFileURLs:
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(selection.map(\.absoluteString).joined(separator: "\n"), forType: .string)
        case .reveal: NSWorkspace.shared.open(request.directory)
        default: break
        }
    }
    func compress() {
        guard state.enabled(.files), !busy, let folder else { return }
        let sources = selection.isEmpty ? [folder] : selection
        let panel = NSSavePanel(); panel.allowedContentTypes = [.zip]; panel.canCreateDirectories = true
        panel.directoryURL = sources[0].deletingLastPathComponent()
        panel.nameFieldStringValue = (sources.count == 1 ? sources[0].lastPathComponent : state.text("归档", "Archive")) + ".zip"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        busy = true
        Task {
            do {
                try await Task.detached(priority: .utility) { try ZipCompressor.create(sources: sources, destination: destination) }.value
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            } catch { state.report(error) }
            busy = false
        }
    }
    func createFile(templateID: String) {
        guard state.enabled(.files), let folder else { return }
        let template = FileTemplateCatalog.template(templateID)
        let ext = template?.id ?? templateID
        let alert = NSAlert(); alert.messageText = state.text("新建文件", "New file")
        alert.addButton(withTitle: state.text("创建", "Create")); alert.addButton(withTitle: state.text("取消", "Cancel"))
        let field = NSTextField(string: state.text("未命名", "Untitled") + "." + ext); field.frame = NSRect(x: 0, y: 0, width: 300, height: 24); alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { state.notice = state.text("文件名无效。", "Invalid file name."); return }
        let target = folder.appendingPathComponent(name)
        do {
            // The stem keeps the template readable when the user types a name
            // without an extension.
            let stem = (name as NSString).deletingPathExtension
            try Data((template?.body(stem: stem.isEmpty ? name : stem) ?? "").utf8).write(to: target, options: .withoutOverwriting)
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } catch { state.report(error) }
    }
    func openTerminal() {
        guard state.enabled(.files), let folder else { return }
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([folder], withApplicationAt: terminal, configuration: .init()) { [weak self] _, error in
            if let error { Task { @MainActor in self?.state.report(error) } }
        }
    }
    func transfer(move: Bool) {
        guard state.enabled(.files), !busy, !selection.isEmpty else { return }
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = state.text("选择目标目录", "Choose destination")
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        // Explicitly choose keep-both for every conflict. No silent destructive replacement.
        let inputs = selection; busy = true
        Task {
            let result = await Task.detached(priority: .userInitiated) { FileTransfer.perform(inputs, into: destination, copy: !move) }.value
            busy = false
            state.notice = state.text("已处理 \(result.completed) 项。", "Processed \(result.completed) items.") + (result.failures.isEmpty ? "" : "\n" + result.failures.joined(separator: "\n"))
        }
    }
    func manageExtension() { FIFinderSyncController.showExtensionManagementInterface() }
}
