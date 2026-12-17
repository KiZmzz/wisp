import Foundation

/// Moving and copying files into a folder. Extracted from the file service so the
/// app bar can reuse it when a file is dropped on a stack, and so the conflict
/// rule is covered by tests instead of living inside a UI callback.
public enum FileTransfer {
    public struct Outcome: Equatable, Sendable {
        public let completed: Int
        public let failures: [String]
        public init(completed: Int, failures: [String]) { self.completed = completed; self.failures = failures }
    }

    /// Moves or copies each source into `folder`, keeping both files on a name
    /// clash (`报告 2.pdf`) — never a silent replacement. A destination inside the
    /// source is refused so a move cannot swallow the folder it lives in.
    public static func perform(_ sources: [URL], into folder: URL, copy: Bool, manager: FileManager = .default) -> Outcome {
        var completed = 0, failures: [String] = []
        let target = folder.resolvingSymlinksInPath().standardizedFileURL
        for source in sources {
            let canonical = source.resolvingSymlinksInPath().standardizedFileURL
            if target.path == canonical.path || target.path.hasPrefix(canonical.path + "/") {
                failures.append(source.lastPathComponent + ": " + "目标文件夹位于源文件夹内部 / Destination is inside the source")
                continue
            }
            do {
                let destination = availableURL(for: source, in: folder, manager: manager)
                if copy { try manager.copyItem(at: source, to: destination) }
                else { try manager.moveItem(at: source, to: destination) }
                completed += 1
            } catch {
                failures.append(source.lastPathComponent + ": " + error.localizedDescription)
            }
        }
        return Outcome(completed: completed, failures: failures)
    }

    /// `name.ext` → `name 2.ext` → `name 3.ext` until something is free. A file
    /// already sitting in the folder under its own name is left alone.
    public static func availableURL(for source: URL, in folder: URL, manager: FileManager = .default) -> URL {
        var target = folder.appendingPathComponent(source.lastPathComponent)
        guard manager.fileExists(atPath: target.path) else { return target }
        if source.resolvingSymlinksInPath().standardizedFileURL == target.resolvingSymlinksInPath().standardizedFileURL { return target }
        let ext = source.pathExtension, stem = source.deletingPathExtension().lastPathComponent
        var suffix = 2
        while manager.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent(stem + " \(suffix)" + (ext.isEmpty ? "" : ".\(ext)"))
            suffix += 1
        }
        return target
    }
}
