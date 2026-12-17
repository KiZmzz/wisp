import Foundation

/// Magnification geometry recovered from PrimoDock 0.12.0.
///
/// Every constant and formula in this file was read out of the arm64 slice of
/// `/Applications/PrimoDock.app/Contents/MacOS/PrimoDock`; the function bodies were
/// disassembled and the floating-point literals decoded from `__DATA`. The evidence,
/// addresses and raw bytes are recorded in
/// `docs/research/evidence/native/primodock/dock-core-engine.md` (section 2.14) and in
/// `docs/research/primodock-逆向报告.md`.
///
/// This is an independent implementation of the observed behaviour. No PrimoDock code,
/// symbol name or asset is copied.

/// The bar's box metrics. Field order matches the analysed 8-word layout
/// (`iconSize @0x00 … magnifiedIconSize @0x38`), so the derived formulas below are the
/// observed ones rather than invented ones.
public struct DockMetrics: Equatable, Sendable {
    public var iconSize: Double
    public var iconSpacing: Double
    public var horizontalPadding: Double
    public var verticalPadding: Double
    public var cornerRadius: Double
    public var bottomMargin: Double
    public var indicatorSize: Double
    public var magnifiedIconSize: Double
    /// `DockMetrics.labelHeadroom`, read as `0x4046000000000000` == 44.0.
    public static let labelHeadroom = 44.0

    public init(
        iconSize: Double,
        iconSpacing: Double = 4,
        horizontalPadding: Double = 8,
        verticalPadding: Double = 4,
        cornerRadius: Double = 24,
        bottomMargin: Double = 8,
        indicatorSize: Double = 3,
        magnifiedIconSize: Double? = nil
    ) {
        self.iconSize = iconSize
        self.iconSpacing = iconSpacing
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.cornerRadius = cornerRadius
        self.bottomMargin = bottomMargin
        self.indicatorSize = indicatorSize
        self.magnifiedIconSize = magnifiedIconSize ?? iconSize
    }

    public var barHeight: Double { iconSize + 2 * verticalPadding }
    public var reservedHeight: Double { barHeight + 2 * bottomMargin }
    public var hiddenSlide: Double { barHeight + 2 * bottomMargin + 2 * indicatorSize }
    /// The window has to be tall enough for a magnified icon plus its label.
    public var windowHeight: Double {
        (max(magnifiedIconSize - iconSize, 0.5 * iconSize) + barHeight + bottomMargin + Self.labelHeadroom).rounded(.up)
    }
    public var magnifies: Bool { magnifiedIconSize > iconSize }

    /// The same metrics at a different icon size, keeping the magnification ratio.
    /// `DockFit` uses this to shrink the bar without losing the lens' proportions —
    /// PrimoDock's `DockAppearance.fitted(iconSize:)` does the same thing.
    public func fitted(iconSize newSize: Double) -> DockMetrics {
        guard iconSize > 0, newSize > 0 else { return self }
        let ratio = newSize / iconSize
        var copy = self
        copy.iconSize = newSize
        copy.magnifiedIconSize = max(newSize, magnifiedIconSize * ratio)
        return copy
    }
}

/// `DockMagnification`: a stateless lens.
public enum DockMagnification {
    /// `DockMagnification.reach` at `0x1006148d0` holds `2.5`.
    public static let reach = 2.5

    /// Distance, in points, at which the lens has fully faded out.
    public static func reachPoints(_ metrics: DockMetrics) -> Double {
        reach * (metrics.iconSize + metrics.iconSpacing)
    }

    /// `DockMagnification.scale(distance:metrics:)` at `0x1003d3e14`.
    ///
    /// ```
    /// guard iconSize > 0, magnifiedIconSize > iconSize else { return 1 }
    /// t      = min(|distance| / (2.5 * (iconSize + iconSpacing)), 1)
    /// window = (1 + cos(pi * t)) / 2
    /// return 1 + (magnifiedIconSize / iconSize - 1) * window
    /// ```
    public static func scale(distance: Double, metrics: DockMetrics) -> Double {
        let small = metrics.iconSize, large = metrics.magnifiedIconSize
        guard small > 0, large > small else { return 1 }
        let reachPoints = reachPoints(metrics)
        guard reachPoints > 0 else { return 1 }
        let t = min(abs(distance) / reachPoints, 1)
        let window = (1 + cos(.pi * t)) / 2
        return 1 + (large / small - 1) * window
    }

    /// `DockMagnification.displacement(distance:metrics:)` at `0x1003d3eb4`.
    ///
    /// This is the exact analytic integral of `scale - 1`, so icons pushed apart by the
    /// lens never overlap and outside the reach radius every icon shifts by the same
    /// constant `(ratio - 1) * reachPoints / 2` — half the extra width on each side.
    ///
    /// ```
    /// guard iconSize > 0, magnifiedIconSize > iconSize else { return 0 }
    /// reachPoints = 2.5 * (iconSize + iconSpacing)
    /// half = (magnifiedIconSize / iconSize - 1) / 2
    /// d    = min(reachPoints, |distance|)
    /// value = half * (d + reachPoints / pi * sin(pi * d / reachPoints))
    /// return distance < 0 ? -value : value
    /// ```
    public static func displacement(distance: Double, metrics: DockMetrics) -> Double {
        let small = metrics.iconSize, large = metrics.magnifiedIconSize
        guard small > 0, large > small else { return 0 }
        let reachPoints = reachPoints(metrics)
        guard reachPoints > 0 else { return 0 }
        let half = (large / small - 1) * 0.5
        let d = min(reachPoints, abs(distance))
        let value = half * (d + reachPoints / .pi * sin(.pi * d / reachPoints))
        return distance < 0 ? -value : value
    }

    /// `DockMagnification.scales(centers:pointerX:metrics:)`. A nil pointer means "the
    /// pointer is not on the bar", which rests every icon at its unmagnified size.
    public static func scales(centers: [Double], pointerX: Double?, metrics: DockMetrics) -> [Double] {
        guard let pointerX else { return Array(repeating: 1, count: centers.count) }
        return centers.map { scale(distance: $0 - pointerX, metrics: metrics) }
    }

    public static func displacements(centers: [Double], pointerX: Double?, metrics: DockMetrics) -> [Double] {
        guard let pointerX else { return Array(repeating: 0, count: centers.count) }
        return centers.map { displacement(distance: $0 - pointerX, metrics: metrics) }
    }
}

/// `DockTileGeometry`: where a tile sits and how big its artwork is drawn.
public enum DockTileGeometry {
    /// `iconBodyRatio` at `0x100609420` holds `0.805`.
    public static let iconBodyRatio = 0.805

    /// Centre-to-centre pitch: `tileSize * (1 + 0.0625)`, the `0.0625` being an inlined
    /// `fmov #0.0625` at `0x10035789c`.
    public static func pitch(_ tileSize: Double) -> Double { tileSize * 1.0625 }
    /// First/last inset: `tileSize * 0.125`.
    public static func inset(_ tileSize: Double) -> Double { tileSize * 0.125 }
    public static func stride(_ tileSize: Double) -> Double { pitch(tileSize) + tileSize }

    /// Which tile the pointer is over, as a pure function of the pointer position.
    public static func iconCenter(pointer: Double, dockStart: Double, tileSize: Double) -> Double {
        let inset = inset(tileSize), stride = stride(tileSize)
        guard stride > 0 else { return dockStart }
        let index = max(((pointer - dockStart - inset) / stride).rounded(.down), 0)
        return dockStart + inset + (index + 0.5) * stride
    }
}
