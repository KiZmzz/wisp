import SwiftUI
import AppKit
import UniformTypeIdentifiers
import HubCore

/// The shelf holds references to files, so dropping a huge folder costs nothing.
/// Items are stored in `shelf.json`; a copy mode is available for files that are
/// about to be moved.
@MainActor
final class ShelfService: ObservableObject {
    let state: HubState
    @Published private(set) var items: [ShelfItem] = []
    private let store: URL
    init(state: HubState) {
        self.state = state
        store = state.directory.appendingPathComponent("shelf.json")
        if let data = try? Data(contentsOf: store), let decoded = try? JSONDecoder().decode([ShelfItem].self, from: data) { items = decoded }
    }
    var shelfFolder: URL { state.directory.appendingPathComponent("Shelf") }
    func exists(_ item: ShelfItem) -> Bool { FileManager.default.fileExists(atPath: item.path) }
    func add(_ urls: [URL]) {
        guard state.enabled(.shelf) else { return }
        let paths = urls.filter(\.isFileURL).map(\.path)
        guard !paths.isEmpty else { return }
        if state.preferences.shelfCopiesFiles {
            items = ShelfStore.adding(paths.compactMap(copyInto), to: items)
        } else {
            items = ShelfStore.adding(paths, to: items)
        }
        save()
    }
    func remove(_ id: String) { items = ShelfStore.removing([id], from: items); save() }
    func clear() { items = []; save() }
    func move(_ id: String, before target: String?) { items = ShelfStore.moving(id, before: target, in: items); save() }
    /// Turns a reference into a copy that survives the original being moved.
    func copy(_ item: ShelfItem) {
        guard let path = copyInto(item.path) else { return }
        items = ShelfStore.adding([path], to: ShelfStore.removing([item.id], from: items))
        save()
    }
    func prune() { items = ShelfStore.pruning(items) { FileManager.default.fileExists(atPath: $0) }; save() }
    private func copyInto(_ path: String) -> String? {
        let source = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: shelfFolder, withIntermediateDirectories: true)
        var target = shelfFolder.appendingPathComponent(source.lastPathComponent)
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) {
            let ext = source.pathExtension
            target = shelfFolder.appendingPathComponent(source.deletingPathExtension().lastPathComponent + " \(suffix)" + (ext.isEmpty ? "" : ".\(ext)"))
            suffix += 1
        }
        do { try FileManager.default.copyItem(at: source, to: target); return target.path }
        catch { state.report(error); return nil }
    }
    private func save() {
        do { try JSONEncoder().encode(items).write(to: store, options: .atomic) } catch { state.report(error) }
    }
}

/// A panel pinned to the right edge of the screen.
@MainActor
final class ShelfPanel {
    private var panel: NSPanel?
    private let service: ShelfService
    private let state: HubState
    init(service: ShelfService, state: HubState) { self.service = service; self.state = state }
    var isVisible: Bool { panel?.isVisible == true }
    func toggle() { isVisible ? hide() : show() }
    func show() {
        guard state.enabled(.shelf) else { return }
        if panel == nil {
            let host = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
            host.level = .floating
            host.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            host.isOpaque = false; host.backgroundColor = .clear; host.hasShadow = true; host.isReleasedWhenClosed = false
            host.isFloatingPanel = true; host.hidesOnDeactivate = false
            host.contentView = NSHostingView(rootView: ShelfView(service: service, state: state, dismiss: { [weak self] in self?.hide() }))
            panel = host
        }
        guard let panel, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let width: CGFloat = 330
        let height = min(visible.height - 120, 640)
        panel.setFrame(NSRect(x: visible.maxX - width - 14, y: visible.midY - height / 2, width: width, height: height), display: false)
        panel.orderFrontRegardless()
    }
    func hide() { panel?.orderOut(nil) }
}

struct ShelfView: View {
    @ObservedObject var service: ShelfService
    @ObservedObject var state: HubState
    var dismiss: () -> Void
    @State private var targeted = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SettingsAppIconBadge(symbol: "tray.full.fill", color: .cyan, size: 24)
                Text(state.text("暂存架", "Shelf"))
                    .font(.system(size: 13.5, weight: .semibold))
                Text("\(service.items.count)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                Spacer()
                if !service.items.isEmpty {
                    Button { service.prune() } label: {
                        Image(systemName: "wand.and.sparkles")
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 24, height: 24)
                            .background(Color.primary.opacity(0.07), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(state.text("清理已失效的条目", "Remove entries that no longer exist"))
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().opacity(0.5)

            if service.items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(state.text("把文件拖到这里", "Drop files here"))
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(state.text("暂存架只记住文件位置，不占空间；需要时再拖出去。", "The shelf remembers where files are instead of copying them, and you drag them out when you need them."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 26)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(service.items) { item in row(item) }
                    }
                    .padding(8)
                }
            }

            Divider().opacity(0.5)

            HStack {
                Toggle(state.text("复制而非引用", "Copy instead of referencing"), isOn: state.binding(\.shelfCopiesFiles))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                Spacer()
                if !service.items.isEmpty {
                    Button(state.text("清空", "Clear")) { service.clear() }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(ShelfGlassSurface(reduceTransparency: reduceTransparency, targeted: targeted, dark: colorScheme == .dark))
        .padding(8)
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            accept(providers)
        }
    }
    private func row(_ item: ShelfItem) -> some View {
        let missing = !service.exists(item)
        return HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.path)).resizable().frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                Text(missing ? state.text("原位置已找不到", "No longer at its original path") : item.url.deletingLastPathComponent().path)
                    .font(.system(size: 10.5)).foregroundStyle(missing ? Color.orange : Color.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { service.remove(item.id) } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help(state.text("移除", "Remove"))
        }
        .padding(.vertical, 6).padding(.horizontal, 10)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { if !missing { NSWorkspace.shared.open(item.url) } }
        .onDrag { NSItemProvider(contentsOf: item.url) ?? NSItemProvider() }
        .contextMenu {
            Button(state.text("在访达中显示", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            Button(state.text("拷贝到暂存架", "Copy into the shelf")) { service.copy(item) }
            Button(state.text("移除", "Remove")) { service.remove(item.id) }
        }
    }
    private func accept(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { lock.lock(); urls.append(url); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) { service.add(urls) }
        return true
    }
}

private struct ShelfGlassSurface: ViewModifier {
    let reduceTransparency: Bool
    let targeted: Bool
    let dark: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(targeted ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: targeted ? 2 : 0.7))
        } else {
            content
                .glassEffect(.regular, in: shape)
                .overlay(shape.strokeBorder(targeted ? Color.accentColor : Color.white.opacity(dark ? 0.18 : 0.45), lineWidth: targeted ? 2 : 0.6))
        }
    }
}
