import AppKit
import HubCore
import Combine

@MainActor
final class ArchiveService: ObservableObject {
    let state: HubState
    @Published private(set) var source: URL?
    @Published private(set) var destination: URL?
    @Published var password = ""
    @Published private(set) var entries: [ArchiveMember] = []
    @Published private(set) var busy = false
    @Published private(set) var progress = ""
    @Published private(set) var result: URL?
    @Published private(set) var error: String?
    private var cancellation: ArchiveCancellation?
    private var operationID: UInt64 = 0
    /// Test-only seams defaulting to real `ArchiveEngine` implementations.
    var listArchive: @Sendable (URL, String, ArchiveCancellation) throws -> [ArchiveMember] = { url, secret, token in
        try ArchiveEngine.list(url, password: secret, cancellation: token)
    }
    var extractArchive: @Sendable (URL, URL, String, ArchiveCancellation, @escaping @Sendable (Int, Int64) -> Void) throws -> URL = { src, dst, secret, token, progress in
        try ArchiveEngine.extract(src, to: dst, password: secret, cancellation: token, progress: progress)
    }
    init(state: HubState) { self.state = state }
    /// A single-file compressed stream restores one file instead of a folder.
    var singleFileStream: Bool { entries.count == 1 && entries[0].singleFileStream }
    func chooseSource() {
        guard !busy else { return }
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.begin { [weak self] response in
            Task { @MainActor in if response == .OK, let url = panel.url { self?.select(url) } }
        }
    }
    func select(_ url: URL, preview: Bool = true) {
        guard state.enabled(.files), !busy, url.isFileURL else { return }
        source = url; destination = url.deletingLastPathComponent(); password = ""; entries = []; result = nil; error = nil
        if preview { inspect() }
    }
    func fromContextMenu(_ url: URL, chooseDestination: Bool) {
        guard state.enabled(.files), !busy else { return }
        select(url, preview: false)
        if chooseDestination { self.chooseDestination(extractAfterChoosing: true) }
        else { extract() }
    }
    func chooseDestination(extractAfterChoosing: Bool = false) {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard let self, response == .OK else { return }
                self.destination = panel.url
                if extractAfterChoosing { self.extract() }
            }
        }
    }
    func inspect() {
        guard state.enabled(.files), !busy, let source else { return }
        operationID &+= 1
        let op = operationID
        let token = ArchiveCancellation(), secret = password
        let lister = listArchive
        cancellation = token; busy = true; error = nil; entries = []; progress = state.text("正在读取目录…", "Reading archive…")
        let worker = Task.detached(priority: .userInitiated) {
            Result { try lister(source, secret, token) }
        }
        Task { @MainActor [weak self] in
            let outcome = await worker.value
            guard let self, self.operationID == op else { return }
            switch outcome {
            case .success(let list):
                self.entries = list
            case .failure(let err):
                if !token.isCancelled { self.error = err.localizedDescription }
            }
            self.busy = false
            self.progress = ""
            if self.cancellation === token { self.cancellation = nil }
        }
    }
    func extract() {
        guard state.enabled(.files), !busy, let source, let destination else { return }
        operationID &+= 1
        let op = operationID
        let token = ArchiveCancellation(), secret = password, english = state.english
        let extractor = extractArchive
        cancellation = token; busy = true; error = nil; result = nil; progress = state.text("正在解压…", "Extracting…")
        let reportProgress: @Sendable (Int, Int64) -> Void = { [weak self] count, bytes in
            Task { @MainActor in
                guard let self, self.operationID == op, !token.isCancelled else { return }
                let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                self.progress = english ? "\(count) entries · \(size)" : "\(count) 项 · \(size)"
            }
        }
        let worker = Task.detached(priority: .userInitiated) {
            Result {
                try extractor(source, destination, secret, token, reportProgress)
            }
        }
        Task { @MainActor [weak self] in
            let outcome = await worker.value
            guard let self, self.operationID == op else { return }
            switch outcome {
            case .success(let url):
                self.result = url
            case .failure(let err):
                if !token.isCancelled { self.error = err.localizedDescription }
            }
            self.password = ""
            self.busy = false
            self.progress = ""
            if self.cancellation === token { self.cancellation = nil }
        }
    }
    /// Cancels any active inspect/extract operation immediately, clears in-memory password,
    /// and bumps `operationID` so late progress/completion callbacks from the cancelled
    /// operation can never pollute a subsequent archive operation.
    func cancel() {
        operationID &+= 1
        cancellation?.cancel()
        cancellation = nil
        password = ""
        busy = false
        progress = ""
    }
}
