import AppKit
import SwiftUI
import HubCore

/// Resolved optical parameters for the Dock bar's Liquid Glass plate, driven by the
/// continuous `dockGlassFrost` slider (`0.0` ultra-clear -> `1.0` frosted) and `dockOpacity`.
struct DockGlassRecipe: Equatable {
    let style: NSGlassEffectView.Style
    let plateAlpha: CGFloat
    let rimAlpha: CGFloat
    let showsShadow: Bool

    static func resolve(
        frost rawFrost: Double,
        opacity rawOpacity: Double,
        reduceTransparency: Bool,
        legacyRegular: Bool = false,
        forceRegular: Bool = false
    ) -> DockGlassRecipe {
        let opacity = CGFloat(max(0.2, min(1.0, rawOpacity.isFinite ? rawOpacity : 1.0)))
        if legacyRegular || reduceTransparency || forceRegular {
            return DockGlassRecipe(style: .regular, plateAlpha: opacity, rimAlpha: opacity, showsShadow: true)
        }
        let frost = max(0.0, min(1.0, rawFrost.isFinite ? rawFrost : 0.20))
        if frost < 0.65 {
            // Clear Liquid Glass range: ramps plate density smoothly from ultra-clear
            // crystal glass (0.22) up to standard macOS Clear glass (1.0) while keeping
            // a crisp specular rim so the capsule boundary reads clearly on any wallpaper.
            let t = CGFloat(frost / 0.65)
            let plate = (0.22 + t * 0.78) * opacity
            let rim = (0.95 - t * 0.20) * opacity
            return DockGlassRecipe(style: .clear, plateAlpha: plate, rimAlpha: rim, showsShadow: false)
        } else {
            // Frosted / Tinted Regular Liquid Glass range: transitions into native Regular
            // frosted glass with full legibility and subtle plate elevation shadow.
            let t = CGFloat((frost - 0.65) / 0.35)
            let plate = (0.72 + t * 0.28) * opacity
            return DockGlassRecipe(style: .regular, plateAlpha: plate, rimAlpha: opacity, showsShadow: true)
        }
    }
}

/// Single source of truth for DesktopHub's Dock Liquid Glass appearance.
@MainActor
final class LiquidGlassAppearance: ObservableObject {
    static let shared = LiquidGlassAppearance()

    static let didChangeNotification = Notification.Name("dev.local.DesktopHub.liquidGlassDidChange")

    @Published private(set) var preference: LiquidGlassStyle = .system
    @Published private(set) var dockGlassFrost: Double = 0.20
    @Published private(set) var systemTintAmount: Double = 0
    @Published private(set) var reduceTransparency: Bool = false

    private var observers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    private init() {
        refreshSystemState(notify: false)
        installObservers()
    }

    var effectiveIsClear: Bool {
        Self.resolveIsClear(
            preference: preference,
            systemTintAmount: systemTintAmount,
            reduceTransparency: reduceTransparency,
            forceRegular: BenchConfig.value("DESKTOPHUB_GLASS_STYLE") == "regular"
        )
    }

    var appKitStyle: NSGlassEffectView.Style {
        effectiveIsClear ? .clear : .regular
    }

    var swiftUIGlass: Glass {
        effectiveIsClear ? .clear : .regular
    }

    func dockRecipe(opacity: Double, legacyRegular: Bool = false) -> DockGlassRecipe {
        DockGlassRecipe.resolve(
            frost: dockGlassFrost,
            opacity: opacity,
            reduceTransparency: reduceTransparency,
            legacyRegular: legacyRegular,
            forceRegular: BenchConfig.value("DESKTOPHUB_GLASS_STYLE") == "regular"
        )
    }

    /// Pure resolution helper so unit tests can verify every combination without touching
    /// system accessibility or global preferences.
    nonisolated static func resolveIsClear(
        preference: LiquidGlassStyle,
        systemTintAmount: Double,
        reduceTransparency: Bool,
        forceRegular: Bool = false
    ) -> Bool {
        if reduceTransparency || forceRegular { return false }
        switch preference {
        case .clear: return true
        case .frosted: return false
        case .system: return systemTintAmount <= 0.01
        }
    }

    func update(preference next: LiquidGlassStyle, frost nextFrost: Double? = nil) {
        let prevClear = effectiveIsClear
        let prevFrost = dockGlassFrost
        let changedPref = preference != next
        if changedPref { preference = next }
        if let nextFrost {
            let clamped = max(0.0, min(1.0, nextFrost.isFinite ? nextFrost : 0.20))
            if abs(dockGlassFrost - clamped) > 0.0001 { dockGlassFrost = clamped }
        }
        refreshSystemState(notify: false)
        if changedPref || prevClear != effectiveIsClear || abs(prevFrost - dockGlassFrost) > 0.0001 {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    func refreshSystemState(notify: Bool = true) {
        let prevClear = effectiveIsClear
        let nextReduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let nextTint = Self.readSystemGlassTintAmount()
        if reduceTransparency != nextReduce { reduceTransparency = nextReduce }
        if abs(systemTintAmount - nextTint) > 0.001 { systemTintAmount = nextTint }
        if notify && prevClear != effectiveIsClear {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    /// Read-only inspection of macOS's global Liquid Glass slider value (`NSGlassTintAmount`).
    /// Falls back to `0` (Clear) when absent.
    nonisolated static func readSystemGlassTintAmount() -> Double {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        if let value = CFPreferencesCopyAppValue("NSGlassTintAmount" as CFString, kCFPreferencesAnyApplication) as? NSNumber {
            return value.doubleValue
        }
        return 0
    }

    private func installObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        observers.append(
            workspaceCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.refreshSystemState() }
            }
        )
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.refreshSystemState() }
            }
        )
        let distributed = DistributedNotificationCenter.default()
        for name in [
            Notification.Name("AppleInterfaceThemeChangedNotification"),
            Notification.Name("com.apple.accessibility.api")
        ] {
            distributedObservers.append(
                distributed.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.refreshSystemState() }
                }
            )
        }
    }
}

/// Applies high-legibility native Regular Liquid Glass to floating toolbars, overlays,
/// and panels (such as Capture toolbars and HUDs), keeping icons and text crisp over busy
/// backgrounds while respecting Accessibility Reduce Transparency.
///
/// The Clear / Frosted preference in `LiquidGlassAppearance` is intentionally scoped to
/// the Dock bar so floating tools never become hard to read over dense text.
struct HubGlassSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    var showsRim: Bool = true
    var shadowRadius: CGFloat = 0
    var shadowY: CGFloat = 0
    var shadowOpacityDark: Double = 0.32
    var shadowOpacityLight: Double = 0.14
    var legibilityVeil: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var envReduceTransparency

    private var reduceTransparency: Bool { envReduceTransparency || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    private var dark: Bool { colorScheme == .dark }

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.8))
                .shadow(color: shadowRadius > 0 ? .black.opacity(dark ? shadowOpacityDark : shadowOpacityLight) : .clear,
                        radius: shadowRadius, y: shadowY)
        } else {
            content
                .background {
                    if legibilityVeil {
                        shape.fill(dark
                            ? Color(red: 0.12, green: 0.13, blue: 0.15).opacity(0.52)
                            : Color.white.opacity(0.58))
                    }
                }
                .glassEffect(.regular, in: shape)
                .overlay {
                    if showsRim {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: dark
                                    ? [.white.opacity(0.26), .white.opacity(0.08), .white.opacity(0.14)]
                                    : [.white.opacity(0.88), .black.opacity(0.08), .white.opacity(0.42)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.8
                        )
                    }
                }
                .shadow(color: shadowRadius > 0 ? .black.opacity(dark ? shadowOpacityDark : shadowOpacityLight) : .clear,
                        radius: shadowRadius, y: shadowY)
        }
    }
}

extension View {
    func hubGlassSurface<S: InsettableShape>(
        in shape: S,
        showsRim: Bool = true,
        shadowRadius: CGFloat = 0,
        shadowY: CGFloat = 0,
        shadowOpacityDark: Double = 0.32,
        shadowOpacityLight: Double = 0.14,
        legibilityVeil: Bool = false
    ) -> some View {
        modifier(HubGlassSurface(
            shape: shape,
            showsRim: showsRim,
            shadowRadius: shadowRadius,
            shadowY: shadowY,
            shadowOpacityDark: shadowOpacityDark,
            shadowOpacityLight: shadowOpacityLight,
            legibilityVeil: legibilityVeil
        ))
    }
}
