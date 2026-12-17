import Foundation
import OSLog

/// Watches folders with vnode sources, so a stack tile and the Trash tile learn about a
/// change the moment it happens instead of polling on a timer.
///
/// This is the counterpart of PrimoDock's `FolderWatch`, which is what backs
/// `DownloadsWatcher.newCount` and `TrashWatcher.isFull`. One vnode source per folder,
/// no repeating timer, and nothing at all while the bar is off.
final class DockFolderWatch {
    private static let log = Logger(subsystem: "dev.local.DesktopHub", category: "DockStackWatch")
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private let queue = DispatchQueue(label: "dev.local.DesktopHub.dockwatch", qos: .utility)
    private var pending: DispatchWorkItem?
    private var generation = 0

    /// Called on the main queue, coalesced, after any watched folder changes.
    var onChange: (@MainActor () -> Void)?

    /// Replaces the watched set. Re-watching an unchanged path is a no-op, so this can be
    /// called from the ordinary refresh path without tearing anything down.
    func watch(_ paths: [String]) {
        let wanted = Set(paths)
        for (path, source) in sources where !wanted.contains(path) {
            source.cancel()
            sources.removeValue(forKey: path)
        }
        for path in wanted where sources[path] == nil {
            let descriptor = open(path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: queue
            )
            source.setEventHandler { [weak self] in self?.signal() }
            source.setCancelHandler { close(descriptor) }
            sources[path] = source
            source.resume()
        }
    }

    private func signal() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pending?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                Task { @MainActor in self.onChange?() }
            }
            self.pending = work
            // A folder being written into fires many events; one refresh per burst is enough.
            self.queue.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
        }
    }

    func stop() {
        pending?.cancel(); pending = nil
        for source in sources.values { source.cancel() }
        sources.removeAll()
    }

    deinit { for source in sources.values { source.cancel() } }
}
