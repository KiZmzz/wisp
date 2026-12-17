import SwiftUI
import UniformTypeIdentifiers
import HubCore

/// The Launchpad and the app bar exchange a launcher item id as plain text.
///
/// The drop side asks for the abstract `public.text` type rather than
/// `public.utf8-plain-text`: an `NSString` drag registers a concrete text type,
/// and asking for a concrete one means the negotiation can fail even though the
/// payload is right there.
enum LauncherDrag {
    static let applicationID = UTType(exportedAs: "dev.local.desktophub.application-id", conformingTo: .text)
    static let batchID = UTType(exportedAs: "dev.local.desktophub.launcher-selection", conformingTo: .data)
    static let types: [UTType] = [batchID, applicationID, .text]
    static func provider(for ids: [String]) -> NSItemProvider {
        let provider = provider(for: ids.first ?? "")
        if ids.count > 1, let data = try? JSONEncoder().encode(ids) {
            provider.registerDataRepresentation(forTypeIdentifier: batchID.identifier, visibility: .ownProcess) { completion in completion(data, nil); return nil }
        }
        return provider
    }
    @MainActor static func ids(from providers: [NSItemProvider], then handle: @escaping @MainActor ([String]) -> Void) -> Bool {
        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(batchID.identifier) }) {
            provider.loadDataRepresentation(forTypeIdentifier: batchID.identifier) { data, _ in
                guard let data, data.count <= 65536, let ids = try? JSONDecoder().decode([String].self, from: data),
                      !ids.isEmpty, ids.count <= 512, ids.allSatisfy({ !$0.isEmpty }) else { return }
                Task { @MainActor in handle(ids) }
            }
            return true
        }
        return id(from: providers) { handle([$0]) }
    }
    static func provider(for id: String) -> NSItemProvider {
        let provider = NSItemProvider(object: id as NSString)
        provider.registerDataRepresentation(forTypeIdentifier: applicationID.identifier, visibility: .all) { completion in
            completion(Data(id.utf8), nil); return nil
        }
        return provider
    }
    /// Returns false when there is nothing to load, so the caller can reject the drop.
    @MainActor
    static func id(from providers: [NSItemProvider], then handle: @escaping @MainActor (String) -> Void) -> Bool {
        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(applicationID.identifier) }) {
            provider.loadDataRepresentation(forTypeIdentifier: applicationID.identifier) { data, _ in
                guard let data, data.count <= 4096, let id = String(data: data, encoding: .utf8), !id.isEmpty else { return }
                Task { @MainActor in handle(id) }
            }
            return true
        }
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let id = object as? String, !id.isEmpty else { return }
            Task { @MainActor in handle(id) }
        }
        return true
    }
}

/// File drops, used by the app bar for "open with this app", "file this into that
/// stack" and "move to Trash".
enum FileDrop {
    @MainActor
    static func urls(from providers: [NSItemProvider], then handle: @escaping @MainActor ([URL]) -> Void) -> Bool {
        let files = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !files.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var collected = Array<URL?>(repeating: nil, count: files.count)
        for (index, provider) in files.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { lock.lock(); collected[index] = url; lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let value = collected.compactMap { $0 }
            Task { @MainActor in handle(value) }
        }
        return true
    }
}

/// Handles a drop on the app bar.
///
/// Three payloads mean three different things: an application bundle gets added
/// to the bar, a launcher item id moves or pins an entry, and any other file is
/// opened with the icon it landed on — or ignored when it landed on the bar's
/// own background.
@MainActor
enum DockDrop {
    static func accept(_ providers: [NSItemProvider], coordinator: HubCoordinator, before target: String?, openWith app: InstalledApp?, after: Bool = false, visibleOrder: [String]? = nil) -> Bool {
        if providers.contains(where: { $0.hasItemConformingToTypeIdentifier(LauncherDrag.applicationID.identifier) }) {
            return LauncherDrag.id(from: providers) { id in
                place(id, coordinator: coordinator, before: target, after: after, visibleOrder: visibleOrder)
            }
        }
        if providers.contains(where: { $0.canLoadObject(ofClass: URL.self) }) {
            return FileDrop.urls(from: providers) { urls in
                let bundles = urls.filter { $0.pathExtension.lowercased() == "app" }
                guard !bundles.isEmpty else {
                    if let app { coordinator.open(urls, with: app) }
                    return
                }
                pin(bundles, coordinator: coordinator, before: target, after: after, visibleOrder: visibleOrder)
            }
        }
        return LauncherDrag.id(from: providers) { id in
            place(id, coordinator: coordinator, before: target, after: after, visibleOrder: visibleOrder)
        }
    }

    /// A payload that names an existing dock item — a spacer, or an icon being dragged
    /// along the bar — is moved. A launcher id from the Launchpad is inserted.
    private static func place(_ id: String, coordinator: HubCoordinator, before target: String?, after: Bool, visibleOrder: [String]?) {
        guard coordinator.state.placeDockPayload(id, before: target, after: after) else { return }
        guard var order = visibleOrder else { return }
        order = DockOrdering.inserting(id, before: target, into: order, after: after)
        let seen = Set(order)
        coordinator.state.update { $0.dockAppOrder = order + $0.dockAppOrder.filter { !seen.contains($0) } }
    }

    private static func pin(_ bundles: [URL], coordinator: HubCoordinator, before target: String?, after: Bool, visibleOrder: [String]?) {
        let ids = bundles.map { coordinator.state.registerApp(at: $0) }
        var order = visibleOrder
        for id in after && target != nil ? Array(ids.reversed()) : ids {
            coordinator.state.insertApp(id: id, before: target, after: after)
            if var current = order {
                current = DockOrdering.inserting(id, before: target, into: current, after: after)
                order = current
            }
        }
        guard let order else { return }
        let seen = Set(order)
        coordinator.state.update { $0.dockAppOrder = order + $0.dockAppOrder.filter { !seen.contains($0) } }
    }
}
