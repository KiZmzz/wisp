import Foundation

/// A task-specific arrangement, independent of macOS Spaces. Switching never
/// opens, hides or quits applications; running apps remain reachable.
public struct DockScene: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var items: [DockItem]
    public var appOrder: [String]
    public var itemOrder: [String]
    public init(name: String, items: [DockItem], appOrder: [String], itemOrder: [String] = []) {
        id = UUID(); self.name = name; self.items = items; self.appOrder = appOrder; self.itemOrder = itemOrder
    }
    private enum CodingKeys: String, CodingKey { case id, name, items, appOrder, itemOrder }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id); name = try c.decode(String.self, forKey: .name)
        items = try c.decode([DockItem].self, forKey: .items)
        appOrder = try c.decode([String].self, forKey: .appOrder)
        itemOrder = try c.decodeIfPresent([String].self, forKey: .itemOrder) ?? []
    }

}

public enum DockAppearancePreset: String, CaseIterable, Identifiable {
    case compact, balanced, spacious
    public var id: String { rawValue }
}

extension HubPreferences {
    public mutating func applyDockAppearance(_ preset: DockAppearancePreset) {
        dockOpacity = 1; dockBorderWidth = 0; dockReflections = false
        dockCornerScale = 0.42; dockHoverEffect = "magnify"
        switch preset {
        case .compact: dockIconSize = 40; dockSpacing = 2; dockEdgeGap = 4; dockHoverScale = 1.2
        case .balanced: dockIconSize = 48; dockSpacing = 4; dockEdgeGap = 8; dockHoverScale = 1.35
        case .spacious: dockIconSize = 60; dockSpacing = 6; dockEdgeGap = 10; dockHoverScale = 1.4
        }
    }

    /// Save the outgoing arrangement before loading the next one, so edits made
    /// by drag/drop are retained without an extra write for every pointer move.
    public mutating func selectDockScene(_ id: UUID) {
        guard dockScenes.contains(where: { $0.id == id }), id != activeDockSceneID else { return }
        saveActiveDockScene()
        guard let next = dockScenes.first(where: { $0.id == id }) else { return }
        dockItems = next.items; dockAppOrder = next.appOrder; dockItemOrder = next.itemOrder; activeDockSceneID = id
    }
    public mutating func createDockScene(name: String, originalName: String) {
        let title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        guard !title.isEmpty, dockScenes.count < 20 else { return }
        if dockScenes.isEmpty {
            let original = DockScene(name: originalName, items: dockItems, appOrder: dockAppOrder, itemOrder: dockItemOrder)
            dockScenes = [original]; activeDockSceneID = original.id
        }
        saveActiveDockScene()
        let scene = DockScene(name: title, items: dockItems, appOrder: dockAppOrder, itemOrder: dockItemOrder)
        dockScenes.append(scene); activeDockSceneID = scene.id
    }
    public mutating func removeDockScene(_ id: UUID) {
        guard dockScenes.count > 1, dockScenes.contains(where: { $0.id == id }) else { return }
        if activeDockSceneID == id, let next = dockScenes.first(where: { $0.id != id }) { selectDockScene(next.id) }
        dockScenes.removeAll { $0.id == id }
    }
    private mutating func saveActiveDockScene() {
        guard let index = dockScenes.firstIndex(where: { $0.id == activeDockSceneID }) else { return }
        dockScenes[index].items = dockItems; dockScenes[index].appOrder = dockAppOrder; dockScenes[index].itemOrder = dockItemOrder
    }
}
