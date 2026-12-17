import Foundation

/// A blank tile in the bar. PrimoDock's `SpacerVariant` has exactly two cases
/// (`small-spacer-tile` = 17, `flex-spacer-tile` = 16, read from the binary), and it
/// writes them into the system Dock's plist with `tile-type = spacer-tile`.
///
/// The widths are ours: only the two names are evidence, the point sizes are not
/// present in the binary, so they are chosen to match the system Dock's own behaviour.
public enum DockSpacer: String, Codable, CaseIterable, Identifiable, Sendable {
    case small
    case flex
    /// A visible divider. Legacy small/flex values remain readable.
    case divider
    public var id: String { rawValue }
    /// The name PrimoDock writes into `com.apple.dock`'s `tile-type`.
    public var tileType: String? {
        switch self { case .small: return "small-spacer-tile"; case .flex: return "flex-spacer-tile"; case .divider: return nil }
    }
    public func width(iconSize: Double) -> Double {
        switch self {
        case .small: return (iconSize * 0.5).rounded()
        case .flex: return iconSize
        case .divider: return DockBarLayout.dividerWidth
        }
    }
}

/// One entry in the app bar, in the order the user arranged.
///
/// PrimoDock models this as `Profile.items` / `Profile.others`; we keep a single flat
/// list so spacers, apps and stacks share one ordering. `value` is the bundle
/// identifier, the folder path, or the spacer's raw name.
public struct DockItem: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case app, stack, spacer
    }
    public var id: String
    public var kind: Kind
    public var value: String

    public init(id: String, kind: Kind, value: String) {
        self.id = id; self.kind = kind; self.value = value
    }
    public init(app id: String) { self.init(id: "app:" + id, kind: .app, value: id) }
    public init(stack path: String) { self.init(id: "stack:" + path, kind: .stack, value: path) }
    public init(spacer: DockSpacer) {
        self.init(id: "spacer:" + UUID().uuidString, kind: .spacer, value: spacer.rawValue)
    }
    public var spacer: DockSpacer? { kind == .spacer ? DockSpacer(rawValue: value) : nil }
}

public enum DockLayout {
    /// New running apps join the application group before trailing folders.
    /// Explicitly arranged transient apps keep their saved positions.
    public static func presented(_ items: [DockItem], appIDs: [String], order: [String]) -> [DockItem] {
        var seen = Set(items.map(\.id))
        let transient = appIDs.map(DockItem.init(app:)).filter { seen.insert($0.id).inserted }
        let ranks = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let fresh = transient.filter { ranks[$0.id] == nil }
        let freshIDs = Set(fresh.map(\.id))
        var result = (items + transient).enumerated().sorted {
            let a = ranks[$0.element.id] ?? Int.max, b = ranks[$1.element.id] ?? Int.max
            return a == b ? $0.offset < $1.offset : a < b
        }.map(\.element).filter { !freshIDs.contains($0.id) }
        let index = result.lastIndex { $0.kind == .app }.map { $0 + 1 } ?? 0
        result.insert(contentsOf: fresh, at: index)
        return result
    }
    /// Identity of a layout, ignoring spacer ids. A fresh read mints new spacer ids, so
    /// comparing those would treat an unchanged Dock as a new arrangement.
    public static func signature(_ items: [DockItem]) -> [String] {
        items.map { "\($0.kind.rawValue):\($0.value)" }
    }

    /// Keeps spacer ids that are already on the bar when a system Dock read comes back
    /// with the same spacers. New apps and folders pass through.
    public static func reconcilingSpacers(_ incoming: [DockItem], keeping existing: [DockItem]) -> [DockItem] {
        var pool = existing.filter { $0.kind == .spacer }
        return incoming.map { item in
            guard item.kind == .spacer, let index = pool.firstIndex(where: { $0.value == item.value }) else { return item }
            return pool.remove(at: index)
        }
    }

    public static func appIDs(_ items: [DockItem]) -> [String] {
        items.compactMap { $0.kind == .app ? $0.value : nil }
    }
    public static func stackPaths(_ items: [DockItem]) -> [String] {
        items.compactMap { $0.kind == .stack ? $0.value : nil }
    }
    public static func spacers(_ items: [DockItem]) -> [(id: String, spacer: DockSpacer)] {
        items.compactMap { item in item.spacer.map { (item.id, $0) } }
    }

    /// Applies a new ordered app list while leaving spacers and stacks where they are.
    ///
    /// Apps fill the app slots of the existing list in order. Anything left over lands
    /// directly after the last app, not at the very end of the bar: pinning a new app
    /// from the Launchpad should join the other apps rather than appear behind the
    /// Downloads stack. With no app slots at all the extras are appended.
    public static func replacingApps(_ items: [DockItem], with apps: [String]) -> [DockItem] {
        var remaining = apps
        var result = items.compactMap { item -> DockItem? in
            guard item.kind == .app else { return item }
            guard !remaining.isEmpty else { return nil }
            return DockItem(app: remaining.removeFirst())
        }
        guard !remaining.isEmpty else { return result }
        let insertAt = result.lastIndex { $0.kind == .app }.map { $0 + 1 } ?? result.endIndex
        result.insert(contentsOf: remaining.map(DockItem.init(app:)), at: insertAt)
        return result
    }

    public static func replacingStacks(_ items: [DockItem], with paths: [String]) -> [DockItem] {
        var remaining = paths
        var result = items.compactMap { item -> DockItem? in
            guard item.kind == .stack else { return item }
            guard !remaining.isEmpty else { return nil }
            return DockItem(stack: remaining.removeFirst())
        }
        for path in remaining { result.append(DockItem(stack: path)) }
        return result
    }

    /// Drops items whose app or folder no longer exists, keeping order and spacers.
    public static func pruning(_ items: [DockItem], contains: (DockItem) -> Bool) -> [DockItem] {
        items.filter { $0.kind == .spacer || contains($0) }
    }

    /// Moves an existing item next to `target`, or appends it when `target` is nil.
    public static func moving(id: String, before target: String?, after: Bool, into items: [DockItem]) -> [DockItem] {
        // Dropping an icon onto itself must not move it to the end. Checked before the
        // removal, because afterwards the anchor is gone and the item would be appended.
        if let target, target == id { return items }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return items }
        let moving = items[index]
        var result = items
        result.remove(at: index)
        guard let target, let anchor = result.firstIndex(where: { $0.id == target }) else {
            result.append(moving)
            return result
        }
        result.insert(moving, at: anchor + (after ? 1 : 0))
        return result
    }

    public static func removing(id: String, from items: [DockItem]) -> [DockItem] {
        items.filter { $0.id != id }
    }

    /// The item id for an application.
    ///
    /// A drag carries the bare bundle identifier (that is what the pasteboard holds and
    /// what the Launchpad sends), while the ordered list keys apps as `app:<bundle>`.
    /// Translating in one named place is what keeps "drop an icon on another icon" from
    /// silently doing nothing, which is exactly what it did when the two forms were
    /// compared directly.
    public static func appItemID(for id: String) -> String {
        id.hasPrefix("app:") ? id : "app:" + id
    }
}

/// One laid-out cell in the bar. `DockBarLayout` turns the model into the flat sequence
/// the SwiftUI `HStack` actually renders, so the lens can be given each cell's centre
/// without measuring anything at runtime.
///
/// A cell's width is `flex * iconSize + fixed` rather than a plain number. That is what
/// lets `DockFit` solve for the icon size that makes the whole bar fit: separators are
/// `fixed`, spacers are a fraction of an icon, and tiles are exactly one icon.
public struct DockBarSlot: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable { case tile, separator }
    public var id: String
    public var kind: Kind
    /// Width per unit of icon size.
    public var flex: Double
    /// Width that does not scale with the icon.
    public var fixed: Double

    public init(id: String, kind: Kind, flex: Double, fixed: Double = 0) {
        self.id = id; self.kind = kind; self.flex = flex; self.fixed = fixed
    }
    /// A normal tile: exactly one icon wide.
    public static func tile(_ id: String, flex: Double = 1) -> DockBarSlot {
        DockBarSlot(id: id, kind: .tile, flex: flex)
    }
    /// A spacer, whose width is a share of an icon.
    public static func spacer(_ id: String, _ variant: DockSpacer) -> DockBarSlot {
        if variant == .divider { return separator(id) }
        return DockBarSlot(id: id, kind: .separator, flex: variant == .small ? 0.5 : 1)
    }
    /// A one-point rule centered in the same reserved width as a manual divider.
    public static func separator(_ id: String) -> DockBarSlot {
        DockBarSlot(id: id, kind: .separator, flex: 0, fixed: DockBarLayout.dividerWidth)
    }

    public func width(iconSize: Double) -> Double { flex * iconSize + fixed }
}

/// A mirror image under each icon. PrimoDock samples the icon in rows; the share of the
/// icon's height the reflection occupies is our own choice, because the sampling geometry
/// is a view detail there rather than a stored constant.
public enum DockReflection {
    public static let heightRatio = 0.4
}

public enum DockBarLayout {
    /// Space around a centered divider, excluding the row's equal inter-item gaps.
    public static let dividerWidth = 12.0
    /// Padding around the bar's content, inside the glass.
    public static let padding = 6.0
    /// The `HStack` spacing used by `DockView`.
    public static let spacing = 2.0
    /// Space below an icon for the running indicator.
    public static let indicatorRoom = 4.0

    /// Height of one tile: the icon plus the indicator's room.
    public static func tileHeight(iconSize: Double, reflections: Bool) -> Double {
        iconSize + indicatorRoom + (reflections ? iconSize * DockReflection.heightRatio : 0)
    }
    /// Height of the glass. `DockMetrics.barHeight` has to agree with this exactly, or the
    /// scroll view inside the bar ends up shorter than its own content and clips it.
    public static func barHeight(iconSize: Double, reflections: Bool) -> Double {
        tileHeight(iconSize: iconSize, reflections: reflections) + 2 * padding
    }

    public static func length(_ slots: [DockBarSlot], iconSize: Double, spacing: Double = spacing, leading: Double = padding) -> Double {
        guard !slots.isEmpty else { return leading * 2 }
        return leading * 2 + slots.reduce(0) { $0 + $1.width(iconSize: iconSize) } + spacing * Double(slots.count - 1)
    }

    /// Centre of each slot along the bar's main axis, in the bar's own coordinate space.
    /// Mirrors `HStack`'s placement exactly: equal spacing between fixed-width children.
    public static func centers(_ slots: [DockBarSlot], iconSize: Double, spacing: Double = spacing, leading: Double = padding) -> [Double] {
        var offset = leading
        return slots.map { slot in
            let width = slot.width(iconSize: iconSize)
            defer { offset += width + spacing }
            return offset + width / 2
        }
    }

    /// The separators the lens anchors against, by index into `slots`.
    public static func separatorCenters(_ slots: [DockBarSlot], iconSize: Double, spacing: Double = spacing, leading: Double = padding) -> [Double] {
        let all = centers(slots, iconSize: iconSize, spacing: spacing, leading: leading)
        return zip(slots, all).compactMap { $0.kind == .separator ? $1 : nil }
    }
}

/// Keeps the bar inside the space it has by shrinking the icons instead of letting the
/// content overflow and be clipped at both ends.
///
/// PrimoDock has exactly this as `DockFit`: `minimumIconSize = 16` and a fit that is
/// deliberately a hair under the available width (its safety factor is `0.999`) so
/// rounding can never push the last tile out.
public enum DockFit {
    /// `DockFit.minimumIconSize`.
    public static let minimumIconSize = 16.0
    /// `DockFit`'s safety factor.
    public static let safety = 0.999

    /// The largest icon size, at or below `preferred`, at which every slot still fits
    /// `available`. Never goes below `minimumIconSize`; if even that does not fit, the
    /// caller has to scroll.
    public static func fittedIconSize(
        slots: [DockBarSlot],
        available: Double,
        preferred: Double,
        spacing: Double = DockBarLayout.spacing,
        leading: Double = DockBarLayout.padding,
        minimum: Double = minimumIconSize
    ) -> Double {
        guard !slots.isEmpty, available > 0 else { return preferred }
        let flex = slots.reduce(0) { $0 + $1.flex }
        let fixed = slots.reduce(0) { $0 + $1.fixed } + leading * 2 + spacing * Double(slots.count - 1)
        guard flex > 0 else { return preferred }
        let fits = (available * safety - fixed) / flex
        guard fits.isFinite else { return preferred }
        return max(minimum, min(preferred, fits))
    }
}
