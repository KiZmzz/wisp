import Foundation

public enum FinderFileAction: String, CaseIterable, Sendable {
    /// One action for every new-file type; the extension travels in the URL, so
    /// the catalogue can change without changing this enum.
    case newFile = "new-file"
    case terminal = "terminal", copyTo = "copy-to", moveTo = "move-to", reveal = "reveal"
    case copyNames = "copy-names", copyPaths = "copy-paths", copyFileURLs = "copy-file-urls"
    case extractHere = "extract-here", extractTo = "extract-to", review = "review"
    case compress = "compress-zip"

    public var needsSelection: Bool {
        switch self {
        case .copyTo, .moveTo, .copyNames, .copyPaths, .copyFileURLs, .extractHere, .extractTo: return true
        default: return false
        }
    }

    /// SF Symbol for the Finder menu item.
    public var symbol: String {
        switch self {
        case .newFile: return "doc.badge.plus"
        case .terminal: return "terminal"
        case .reveal: return "magnifyingglass"
        case .copyPaths: return "text.alignleft"
        case .copyNames: return "textformat"
        case .copyFileURLs: return "link"
        case .copyTo: return "folder.badge.plus"
        case .moveTo: return "arrow.right.doc.on.clipboard"
        case .extractHere: return "square.and.arrow.down"
        case .extractTo: return "square.and.arrow.down.on.square"
        case .review: return "doc.text.magnifyingglass"
        case .compress: return "archivebox"
        }
    }

    /// Menu grouping, so separators fall between related actions rather than
    /// being hard-coded in the extension.
    public var group: Int {
        switch self {
        case .newFile: return 0
        case .terminal, .reveal: return 1
        case .copyPaths, .copyNames, .copyFileURLs: return 2
        case .copyTo, .moveTo: return 3
        case .extractHere, .extractTo: return 4
        case .compress: return 5
        case .review: return 6
        }
    }

    /// Compress stays available whatever is selected: turning a folder into a ZIP
    /// is a normal thing to want even when the selection is already an archive.
    public static func available(hasSelection: Bool, archive: Bool) -> [Self] {
        var actions: [Self] = [.newFile, .terminal, .reveal, .copyPaths, .copyNames]
        if hasSelection { actions += [.copyFileURLs, .copyTo, .moveTo] }
        if hasSelection && archive { actions += [.extractHere, .extractTo] }
        actions += [.compress]
        return actions
    }
}

public struct FinderFileRequest: Sendable {
    public let action: FinderFileAction
    public let selection: [URL]
    public let directory: URL
    /// Only for `.newFile`: which catalogue entry to create.
    public let fileExtension: String?
    public static func decode(_ url: URL, token: String) -> Self? {
        guard !token.isEmpty, url.scheme == "desktophub", url.host == "files", url.user == nil, url.password == nil,
              let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func unique(_ name: String) -> String? { let v = q.filter { $0.name == name }; return v.count == 1 ? v[0].value : nil }
        func valid(_ path: String) -> Bool { path.hasPrefix("/") && !path.contains("\0") }
        guard unique("token") == token, let raw = unique("action"), let action = FinderFileAction(rawValue: raw),
              let directory = unique("directory"), valid(directory) else { return nil }
        let paths = q.filter { $0.name == "path" }.compactMap(\.value)
        guard paths.count <= 500, paths.allSatisfy(valid), !action.needsSelection || !paths.isEmpty else { return nil }
        if action == .extractHere || action == .extractTo { guard paths.count == 1 else { return nil } }
        var fileExtension: String?
        if action == .newFile {
            // The extension arrives from the extension process, so it is untrusted
            // input: keep it to a short, plain suffix and never a path fragment.
            guard let raw = unique("ext"), !raw.isEmpty, raw.count <= 16,
                  raw.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
            fileExtension = raw.lowercased()
        }
        return Self(action: action, selection: paths.map { URL(fileURLWithPath: $0) }, directory: URL(fileURLWithPath: directory), fileExtension: fileExtension)
    }
}
