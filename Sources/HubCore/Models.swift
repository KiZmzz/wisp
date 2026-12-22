import Foundation
import CoreGraphics

public enum HubModule: String, Codable, CaseIterable, Identifiable, Sendable {
    case dock, launcher, switcher, layout, capture, recorder, files, mouse, shelf
    public var id: String { rawValue }
    public var symbol: String {
        switch self {
        case .dock: return "dock.rectangle"
        case .launcher: return "square.grid.3x3.fill"
        case .switcher: return "rectangle.on.rectangle"
        case .layout: return "rectangle.split.2x2"
        case .capture: return "camera.viewfinder"
        case .recorder: return "record.circle"
        case .files: return "folder.badge.gearshape"
        case .mouse: return "computermouse"
        case .shelf: return "tray.full"
        }
    }
    public func title(english: Bool) -> String {
        let titles: [HubModule: (String, String)] = [
            .dock: ("应用栏", "Dock"), .launcher: ("经典启动台", "Launchpad"),
            .switcher: ("窗口切换", "Window switcher"), .layout: ("窗口布局", "Window layout"),
            .capture: ("截图与识别", "Capture & recognize"), .recorder: ("屏幕录制", "Screen recorder"),
            .files: ("右键与文件", "Files & context menu"), .mouse: ("鼠标与滚动", "Mouse & scrolling"),
            .shelf: ("暂存架", "Shelf")
        ]
        return english ? titles[self]!.1 : titles[self]!.0
    }
}

public enum CaptureImageFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case png, jpeg
    public var id: String { rawValue }
    public func title(english: Bool) -> String { switch self { case .png: return "PNG"; case .jpeg: return english ? "JPEG" : "JPEG" } }
}

public enum RecordingContainer: String, Codable, CaseIterable, Identifiable, Sendable {
    case mp4, gif
    public var id: String { rawValue }
    public var title: String { self == .mp4 ? "MP4" : "GIF" }
}

public enum RecordingResolution: String, Codable, CaseIterable, Identifiable, Sendable {
    case native, fullHD, hd
    public var id: String { rawValue }
    public func title(english: Bool) -> String {
        switch self {
        case .native: return english ? "Original" : "原始尺寸"
        case .fullHD: return "1080p"
        case .hd: return "720p"
        }
    }
}

public enum RecordingQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case low, medium, high
    public var id: String { rawValue }
    public func title(english: Bool) -> String {
        switch self {
        case .low: return english ? "Small" : "小"
        case .medium: return english ? "Medium" : "中"
        case .high: return english ? "High" : "高"
        }
    }
    public var bitrateFactor: Double { switch self { case .low: 0.35; case .medium: 0.65; case .high: 1.0 } }
    public var gifMaxWidth: Int { switch self { case .low: 360; case .medium: 540; case .high: 720 } }
}

/// Liquid Glass appearance applied to the Dock bar.
public enum LiquidGlassStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, clear, frosted
    public var id: String { rawValue }
    public func title(english: Bool) -> String {
        switch self {
        case .system: return english ? "System" : "跟随系统"
        case .clear: return english ? "Clear" : "透明"
        case .frosted: return english ? "Tinted" : "磨砂"
        }
    }
    public func detail(english: Bool) -> String {
        switch self {
        case .system:
            return english
                ? "Follows macOS Liquid Glass (Clear or Tinted) and Reduce Transparency."
                : "跟随 macOS 系统液态玻璃设置（透明或磨砂）及减少透明度偏好。"
        case .clear:
            return english
                ? "Uses native clear Liquid Glass on the Dock bar for higher translucency."
                : "应用栏使用原生透明液态玻璃（Clear），观感更通透。"
        case .frosted:
            return english
                ? "Uses native tinted Liquid Glass on the Dock bar for stronger contrast."
                : "应用栏使用原生磨砂液态玻璃（Regular），背景对比度更稳。"
        }
    }
}

public struct HubPreferences: Codable, Equatable, Sendable {
    public var language = "zh-Hans"
    /// Persisted completion flag for the first-run setup assistant.
    /// Existing DesktopHub / Wisp preference files that predate this field decode as `true`
    /// so upgrading users are never forced through onboarding again.
    public var onboardingCompleted = false
    /// Whether Wisp performs at most one silent background update check per day once
    /// first-run onboarding is complete and an official update channel is published.
    public var autoCheckUpdates = true
    /// Timestamp of the last completed (successful) update check (persisted for Settings display).
    public var lastUpdateCheckAt: Date?
    /// Timestamp of the last automatic background update check attempt (including failed/timed-out
    /// attempts) so automatic checks strictly honor the once-per-day frequency cap.
    public var lastAutoUpdateAttemptAt: Date?
    /// Build version string (`CFBundleVersion`) the user explicitly chose to skip during
    /// background reminders. Manual checks still surface the latest available release.
    public var skippedUpdateVersion: String?
    public var liquidGlassStyle: LiquidGlassStyle = .system
    /// Continuous Dock Liquid Glass balance from `0.0` (ultra-clear) to `1.0` (frosted).
    public var dockGlassFrost = 0.20
    // Start without global desktop/input changes. User enables each module explicitly.
    public var enabled: Set<HubModule> = [.launcher, .switcher, .layout, .capture, .recorder, .files, .shelf]
    public var dockEdge = "bottom"
    public var dockAutoHide = false
    public var hidesSystemDock = false
    public var dockAllScreens = false
    public var dockIconSize = 44.0
    /// The ordered app bar contents. Apps, folder stacks and spacers live in one list,
    /// the way PrimoDock's `Profile.items` does, so a spacer can sit between any two
    /// icons and be dragged like one.
    public var dockItems: [DockItem] = HubPreferences.defaultDockItems
    public var dockAppOrder: [String] = []
    public var dockItemOrder: [String] = []
    public var dockInitialLayoutResolved = false
    /// The pinned apps, folders and spacers track the system Dock. Running apps are still added live.
    public var dockMirrorsSystemDock = true
    /// The pre-mirror arrangement has been kept as a scene, so later Dock edits must not snapshot again.
    public var dockMirrorBaselineSaved = false
    public var dockScenes: [DockScene] = []
    public var activeDockSceneID: UUID?
    public var dockClickAction = "smart"
    /// How icons react to the pointer: `none`, `scale`, or `magnify` (the lens).
    /// PrimoDock's `HoverEffect` has exactly these three cases.
    public var dockHoverEffect = "magnify"
    /// Largest icon multiple at the pointer. PrimoDock clamps this to 1.0...1.5.
    public var dockHoverScale = 1.35
    /// Empty gaps between Dock icons.
    public var dockSpacing = 4.0
    /// Gap between the bar and the screen edge. PrimoDock clamps this to 0...24.
    public var dockEdgeGap = 8.0
    /// Bar roundness as a share of the icon size. PrimoDock clamps this to 0...0.6.
    public var dockCornerScale = 0.6
    public var dockOpacity = 1.0
    public var dockBorderWidth = 0.0
    /// A mirror image under each icon.
    public var dockReflections = false
    /// Freezes icon positions so a stray drag cannot reorder the bar.
    public var dockLocked = false
    /// The marker under running apps: `dot` or `dash`. PrimoDock's `IndicatorStyle`.
    public var dockIndicator = "dot"

    /// The shipped bar: Finder, Safari and System Settings, then the Downloads stack.
    public static var defaultDockItems: [DockItem] {
        ["com.apple.finder", "com.apple.Safari", "com.apple.systempreferences"].map(DockItem.init(app:))
            + [DockItem(stack: NSHomeDirectory() + "/Downloads")]
    }

    /// Projection of `dockItems`. Keeping these as computed properties means the rest of
    /// the app — pinning from the Launchpad, the drag payload, the settings page — keeps
    /// working on plain arrays while the ordered list stays the single source of truth.
    public var pinnedApps: [String] {
        get { DockLayout.appIDs(dockItems) }
        set { dockItems = DockLayout.replacingApps(dockItems, with: newValue) }
    }
    public var showMinimized = true
    public var showHidden = true
    public var currentScreenOnly = false
    public var previews = false
    public var switcherGroupsApps = true
    public var switcherNumberKeys = true
    public var switcherHoverPreview = true
    public var switcherPreviewDelay = 0.3
    public var switcherCardSize = "medium"
    public var switcherConfirmOnRelease = true
    /// How a closed card leaves: `fragments`, `fade`, or `none`.
    ///
    /// Saved as text rather than an enum so an unknown value from a newer build falls back
    /// instead of failing the whole preferences decode.
    /// Defaults to the dissolve. It used to be opt-in because the fragments were our own
    /// design rather than the reference's: large shards flung downwards. The effect was then
    /// measured frame by frame from a recording of the reference switcher (see
    /// `SwitcherCloseDust`), rebuilt to those numbers — the card is gone in ~16 ms and a
    /// field of 3–4 pt bright specks fades inside the card's own rectangle over ~0.2 s —
    /// and is now the exit the user meets first.
    public var switcherCloseAnimation = "fragments"
    public var layoutGap = 8.0
    public var smoothScroll = true
    public var reverseScroll = false
    public var scrollSpeed = 1.0
    public var scrollDuration = 0.18
    public var excludedApps: [String] = []
    public var recordSystemAudio = false
    public var recordMicrophone = false
    public var recordMicrophoneDeviceID = ""
    public var recordFormat: RecordingContainer = .mp4
    public var recordFPS = 30
    public var recordResolution: RecordingResolution = .native
    public var recordQuality: RecordingQuality = .high
    public var recordCursor = true
    public var recordMouseClicks = false
    public var recordCountdown = 3
    public var recordMaxMinutes = 60
    public var captureFormat: CaptureImageFormat = .png
    public var captureJPEGQuality = 0.9
    public var captureSaveHistory = true
    /// "auto" preserves the source-aware Chinese/English target selection.
    public var captureTranslationTarget = "auto"
    /// Extensions offered by "New file", in catalogue order.
    public var fileTemplates: [String] = FileTemplateCatalog.defaults
    /// Projection of `dockItems`, same reasoning as `pinnedApps`.
    public var dockStacks: [String] {
        get { DockLayout.stackPaths(dockItems) }
        set { dockItems = DockLayout.replacingStacks(dockItems, with: newValue) }
    }
    /// How every stack is shown unless it has its own settings, the way PrimoDock keeps a
    /// default and lets `setStackOptions(_:for:)` override it per entry.
    public var dockStackDefaults = DockStackOptions()
    /// Per-stack overrides, keyed by folder path.
    public var dockStackOptions: [String: DockStackOptions] = [:]
    public func stackOptions(for path: String) -> DockStackOptions {
        dockStackOptions[path] ?? dockStackDefaults
    }
    public mutating func setStackOptions(_ options: DockStackOptions, for path: String) {
        var value = options
        value.limit = DockStackOptions.clamp(value.limit)
        dockStackOptions[path] = value
    }
    /// Counts what landed in a stack since it was last opened, so the tile can badge it.
    /// Persisted because PrimoDock's count survives a relaunch until the stack is opened.
    public var dockStackSeen: [String: Date] = [:]
    /// Show a numeric badge on a stack tile when new entries have arrived.
    public var dockShowsStackCount = true
    /// Show the window preview when the pointer rests on a running app's icon.
    public var dockPreviewOnHover = true
    /// How long the pointer has to rest before that preview appears.
    public var dockPreviewDelay = 0.12
    /// 1 shows the preview for any running app; 2 only for apps with two or more windows.
    public var dockPreviewMinWindows = 1
    /// How a starting app is shown on its icon: `bounce`, `spinner`, or `static`.
    /// Stored even when Reduce Motion forces the static presentation, so the user's choice
    /// comes back when the setting is turned off again.
    public var dockLaunchFeedback = "bounce"
    /// The bar's geometry for the current settings, including the magnified size.
    ///
    /// `barHeight` is the glass, and the panel is deliberately taller than it: a magnified
    /// icon grows upward past the top of the bar, so the window has to carry
    /// `DockMetrics.windowHeight` — the same allowance PrimoDock makes, including its
    /// `labelHeadroom`. Without it the magnified icon is clipped by the panel edge.
    public var dockMetrics: DockMetrics {
        let icon = min(128, max(16, dockIconSize.isFinite ? dockIconSize : 44))
        let magnifies = dockHoverEffect != "none" && dockHoverScale > 1
        // A reflection is drawn under the icon, so the bar itself has to grow too.
        let reflection = dockReflections ? icon * DockReflection.heightRatio : 0
        // `verticalPadding` is half of what surrounds the icon inside the glass, and the
        // glass also carries `DockBarLayout.padding` around its content. Together they have
        // to equal the tile height plus that padding, or the scroll view clips the tiles.
        return DockMetrics(
            iconSize: icon,
            iconSpacing: max(0, min(24, dockSpacing)),
            horizontalPadding: DockBarLayout.padding,
            verticalPadding: DockBarLayout.padding + DockBarLayout.indicatorRoom / 2 + reflection / 2,
            cornerRadius: min(icon * max(0, min(0.6, dockCornerScale)), icon),
            bottomMargin: max(0, min(24, dockEdgeGap)),
            indicatorSize: 3,
            magnifiedIconSize: magnifies ? icon * max(1, min(1.5, dockHoverScale)) : icon
        )
    }
    /// Show a Trash icon at the end of the app bar, so files can be dragged to it.
    public var dockShowsTrash = true
    /// Minimized windows stay reachable in their own group at the end of the bar.
    public var dockShowsMinimized = false
    /// A shelf normally stores references; this copies items into the shelf
    /// folder instead so they survive the original being moved.
    public var shelfCopiesFiles = false
    /// Show a "Recently used" group first when searching in the Launchpad.
    public var launcherRecents = true
    public var launcher = LauncherOptions()
    /// The real Launchpad covers the menu bar and the Dock. Our panel sits below
    /// them unless it is raised, so this decides whether the Launchpad is truly
    /// full screen.
    public var launcherCoversSystemUI = true
    /// Apps the user removed from the Launchpad grid.
    public var hiddenApps: [String] = []
    /// Windows-style snapping: dragging a window to a screen edge tiles it.
    public var snapOnDrag = true
    public var titlebarDoubleClickZoom = true
    /// Require Option while dragging, for people who move windows near edges often.
    public var snapRequiresOption = false
    /// Only combinations the user changed, keyed by `ShortcutAction.rawValue`.
    /// An absent entry means "still using the shipped default".
    public var shortcuts: [String: KeyCombo] = [:]
    public init() {}
    public var english: Bool { language == "en" }

    public var enabledFileTemplates: [FileTemplate] { FileTemplateCatalog.resolve(fileTemplates) }
    public func usesFileTemplate(_ id: String) -> Bool { fileTemplates.contains(id) }
    public mutating func setFileTemplate(_ id: String, enabled: Bool) {
        var ids = fileTemplates
        if enabled { if !ids.contains(id) { ids.append(id) } } else { ids.removeAll { $0 == id } }
        fileTemplates = FileTemplateCatalog.order(ids)
    }

    /// The binding in force for an action, falling back to its shipped default.
    public func shortcut(_ action: ShortcutAction) -> KeyCombo {
        shortcuts[action.rawValue] ?? action.defaultCombo
    }
    public func isCustomized(_ action: ShortcutAction) -> Bool { shortcuts[action.rawValue] != nil }
    public mutating func setShortcut(_ action: ShortcutAction, to combo: KeyCombo) {
        shortcuts[action.rawValue] = combo
    }
    /// Drop the override so the action follows the shipped default again.
    public mutating func resetShortcut(_ action: ShortcutAction) {
        shortcuts.removeValue(forKey: action.rawValue)
    }

    private enum CodingKeys: String, CodingKey {
        case language, onboardingCompleted, liquidGlassStyle, dockGlassFrost, enabled, dockEdge, dockAutoHide, hidesSystemDock, dockAllScreens, dockIconSize, pinnedApps, dockAppOrder
        case showMinimized, showHidden, currentScreenOnly, previews, layoutGap
        case switcherGroupsApps, switcherNumberKeys, switcherHoverPreview, switcherPreviewDelay, switcherCardSize, switcherConfirmOnRelease, switcherCloseAnimation
        case smoothScroll, reverseScroll, scrollSpeed, scrollDuration, excludedApps
        case recordSystemAudio, recordMicrophone, recordMicrophoneDeviceID, recordFormat, recordFPS
        case recordResolution, recordQuality, recordCursor, recordMouseClicks, recordCountdown, recordMaxMinutes
        case captureFormat, captureJPEGQuality, captureSaveHistory, captureTranslationTarget
        case shortcuts
        case fileTemplates, snapOnDrag, snapRequiresOption, titlebarDoubleClickZoom
        case dockStacks, shelfCopiesFiles, launcherRecents, launcher, hiddenApps
        case launcherCoversSystemUI, dockShowsTrash, dockShowsMinimized
        case dockScenes, activeDockSceneID, dockClickAction, dockItemOrder, dockInitialLayoutResolved
        case dockMirrorsSystemDock, dockMirrorBaselineSaved
        case dockItems, dockHoverEffect, dockHoverScale, dockSpacing, dockEdgeGap
        case dockCornerScale, dockOpacity, dockBorderWidth, dockReflections, dockLocked, dockIndicator
        case dockStackDefaults, dockStackOptions, dockStackSeen, dockShowsStackCount
        case dockPreviewOnHover, dockPreviewDelay, dockPreviewMinWindows, dockLaunchFeedback
        case autoCheckUpdates, lastUpdateCheckAt, lastAutoUpdateAttemptAt, skippedUpdateVersion
    }

    /// Decoded field by field so a preference file written by an earlier build
    /// keeps every value it does contain. Synthesised decoding would throw on
    /// the first unknown key and the caller would fall back to all defaults.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            // `try?` flattens, so a thrown type mismatch and a missing key both
            // land on the fallback while every other field still decodes.
            guard let decoded = try? container.decodeIfPresent(T.self, forKey: key) else { return fallback }
            return decoded
        }
        language = value(.language, "zh-Hans")
        // Absent key in an existing preferences file means a pre-onboarding DesktopHub/Wisp user.
        onboardingCompleted = value(.onboardingCompleted, true)
        liquidGlassStyle = value(.liquidGlassStyle, .system)
        let defaultFrost: Double = liquidGlassStyle == .frosted ? 1.0 : 0.20
        let decodedFrost = value(.dockGlassFrost, defaultFrost)
        dockGlassFrost = min(1.0, max(0.0, decodedFrost.isFinite ? decodedFrost : defaultFrost))
        enabled = value(.enabled, [.launcher, .switcher, .layout, .capture, .recorder, .files])
        dockEdge = value(.dockEdge, "bottom")
        dockAutoHide = value(.dockAutoHide, false)
        hidesSystemDock = value(.hidesSystemDock, false)
        dockAllScreens = value(.dockAllScreens, false)
        dockIconSize = value(.dockIconSize, 44)
        dockAppOrder = value(.dockAppOrder, [])
        dockItemOrder = value(.dockItemOrder, [])
        dockInitialLayoutResolved = value(.dockInitialLayoutResolved, false)
        dockMirrorsSystemDock = value(.dockMirrorsSystemDock, true)
        dockMirrorBaselineSaved = value(.dockMirrorBaselineSaved, false)
        dockScenes = value(.dockScenes, [])
        activeDockSceneID = value(.activeDockSceneID, Optional<UUID>.none)
        dockClickAction = value(.dockClickAction, "smart")
        // A preferences file written before the bar had one ordered item list stores two
        // flat arrays. Rebuild the list from them so pinned apps and stacks survive the
        // upgrade, then keep the projections in step from here on.
        if let items = try? container.decodeIfPresent([DockItem].self, forKey: .dockItems) {
            dockItems = items
        } else {
            let apps = value(.pinnedApps, ["com.apple.finder", "com.apple.Safari", "com.apple.systempreferences"])
            let stacks = value(.dockStacks, [NSHomeDirectory() + "/Downloads"])
            dockItems = apps.map(DockItem.init(app:)) + stacks.map(DockItem.init(stack:))
        }
        dockHoverEffect = value(.dockHoverEffect, "magnify")
        dockHoverScale = value(.dockHoverScale, 1.35)
        dockSpacing = value(.dockSpacing, 4)
        dockEdgeGap = value(.dockEdgeGap, 8)
        dockCornerScale = value(.dockCornerScale, 0.6)
        dockOpacity = value(.dockOpacity, 1)
        dockBorderWidth = value(.dockBorderWidth, 0)
        dockReflections = value(.dockReflections, false)
        dockLocked = value(.dockLocked, false)
        dockIndicator = value(.dockIndicator, "dot")
        dockStackDefaults = value(.dockStackDefaults, DockStackOptions())
        dockStackOptions = value(.dockStackOptions, [:])
        dockStackSeen = value(.dockStackSeen, [:])
        dockShowsStackCount = value(.dockShowsStackCount, true)
        dockPreviewOnHover = value(.dockPreviewOnHover, true)
        dockPreviewDelay = value(.dockPreviewDelay, 0.12)
        dockPreviewMinWindows = value(.dockPreviewMinWindows, 1)
        dockLaunchFeedback = value(.dockLaunchFeedback, "bounce")
        showMinimized = value(.showMinimized, true)
        showHidden = value(.showHidden, true)
        currentScreenOnly = value(.currentScreenOnly, false)
        previews = value(.previews, false)
        switcherGroupsApps = value(.switcherGroupsApps, true)
        switcherNumberKeys = value(.switcherNumberKeys, true)
        switcherHoverPreview = value(.switcherHoverPreview, true)
        switcherPreviewDelay = min(1.5, max(0.1, value(.switcherPreviewDelay, 0.3)))
        let cardSize = value(.switcherCardSize, "medium")
        switcherCardSize = ["small", "medium", "large"].contains(cardSize) ? cardSize : "medium"
        switcherConfirmOnRelease = value(.switcherConfirmOnRelease, true)
        let closeAnimation = value(.switcherCloseAnimation, "fragments")
        switcherCloseAnimation = ["fragments", "fade", "none"].contains(closeAnimation) ? closeAnimation : "fragments"
        layoutGap = value(.layoutGap, 8)
        smoothScroll = value(.smoothScroll, true)
        reverseScroll = value(.reverseScroll, false)
        scrollSpeed = value(.scrollSpeed, 1)
        scrollDuration = value(.scrollDuration, 0.18)
        excludedApps = value(.excludedApps, [])
        recordSystemAudio = value(.recordSystemAudio, false)
        recordMicrophone = value(.recordMicrophone, false)
        recordMicrophoneDeviceID = value(.recordMicrophoneDeviceID, "")
        recordFormat = value(.recordFormat, .mp4)
        recordFPS = value(.recordFPS, 30)
        recordResolution = value(.recordResolution, .native)
        recordQuality = value(.recordQuality, .high)
        recordCursor = value(.recordCursor, true)
        recordMouseClicks = value(.recordMouseClicks, false)
        recordCountdown = value(.recordCountdown, 3)
        recordMaxMinutes = value(.recordMaxMinutes, 60)
        captureFormat = value(.captureFormat, .png)
        captureJPEGQuality = value(.captureJPEGQuality, 0.9)
        captureSaveHistory = value(.captureSaveHistory, true)
        let translationTarget = value(.captureTranslationTarget, "auto")
        captureTranslationTarget = ["auto", "zh-Hans", "en", "ja", "ko", "fr", "de"].contains(translationTarget) ? translationTarget : "auto"
        shortcuts = value(.shortcuts, [:])
        fileTemplates = FileTemplateCatalog.order(value(.fileTemplates, FileTemplateCatalog.defaults))
        snapOnDrag = value(.snapOnDrag, true)
        titlebarDoubleClickZoom = value(.titlebarDoubleClickZoom, true)
        snapRequiresOption = value(.snapRequiresOption, false)
        // `dockStacks` was already folded into `dockItems` above; assigning here would
        // overwrite the migrated list with just its stack paths.
        dockShowsTrash = value(.dockShowsTrash, true)
        dockShowsMinimized = value(.dockShowsMinimized, false)
        shelfCopiesFiles = value(.shelfCopiesFiles, false)
        launcherRecents = value(.launcherRecents, true)
        launcher = value(.launcher, LauncherOptions())
        hiddenApps = value(.hiddenApps, [])
        launcherCoversSystemUI = value(.launcherCoversSystemUI, true)
        autoCheckUpdates = value(.autoCheckUpdates, true)
        lastUpdateCheckAt = value(.lastUpdateCheckAt, Optional<Date>.none)
        lastAutoUpdateAttemptAt = value(.lastAutoUpdateAttemptAt, Optional<Date>.none)
        skippedUpdateVersion = value(.skippedUpdateVersion, Optional<String>.none)
    }

    /// Written by hand so the file keeps the `pinnedApps` / `dockStacks` projections as
    /// well as the ordered `dockItems`. They are derived, but having them on disk keeps
    /// the file readable and lets anything that only knows the old shape keep working.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(language, forKey: .language)
        try container.encode(onboardingCompleted, forKey: .onboardingCompleted)
        try container.encode(liquidGlassStyle, forKey: .liquidGlassStyle)
        try container.encode(dockGlassFrost, forKey: .dockGlassFrost)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(dockEdge, forKey: .dockEdge)
        try container.encode(dockAutoHide, forKey: .dockAutoHide)
        try container.encode(hidesSystemDock, forKey: .hidesSystemDock)
        try container.encode(dockAllScreens, forKey: .dockAllScreens)
        try container.encode(dockIconSize, forKey: .dockIconSize)
        try container.encode(dockItems, forKey: .dockItems)
        try container.encode(pinnedApps, forKey: .pinnedApps)
        try container.encode(dockStacks, forKey: .dockStacks)
        try container.encode(dockAppOrder, forKey: .dockAppOrder)
        try container.encode(dockItemOrder, forKey: .dockItemOrder)
        try container.encode(dockInitialLayoutResolved, forKey: .dockInitialLayoutResolved)
        try container.encode(dockMirrorsSystemDock, forKey: .dockMirrorsSystemDock)
        try container.encode(dockMirrorBaselineSaved, forKey: .dockMirrorBaselineSaved)
        try container.encode(dockScenes, forKey: .dockScenes)
        try container.encodeIfPresent(activeDockSceneID, forKey: .activeDockSceneID)
        try container.encode(dockClickAction, forKey: .dockClickAction)
        try container.encode(dockHoverEffect, forKey: .dockHoverEffect)
        try container.encode(dockHoverScale, forKey: .dockHoverScale)
        try container.encode(dockSpacing, forKey: .dockSpacing)
        try container.encode(dockEdgeGap, forKey: .dockEdgeGap)
        try container.encode(dockCornerScale, forKey: .dockCornerScale)
        try container.encode(dockOpacity, forKey: .dockOpacity)
        try container.encode(dockBorderWidth, forKey: .dockBorderWidth)
        try container.encode(dockReflections, forKey: .dockReflections)
        try container.encode(dockLocked, forKey: .dockLocked)
        try container.encode(dockIndicator, forKey: .dockIndicator)
        try container.encode(dockStackDefaults, forKey: .dockStackDefaults)
        try container.encode(dockStackOptions, forKey: .dockStackOptions)
        try container.encode(dockStackSeen, forKey: .dockStackSeen)
        try container.encode(dockShowsStackCount, forKey: .dockShowsStackCount)
        try container.encode(dockPreviewOnHover, forKey: .dockPreviewOnHover)
        try container.encode(dockPreviewDelay, forKey: .dockPreviewDelay)
        try container.encode(dockPreviewMinWindows, forKey: .dockPreviewMinWindows)
        try container.encode(dockLaunchFeedback, forKey: .dockLaunchFeedback)
        try container.encode(showMinimized, forKey: .showMinimized)
        try container.encode(showHidden, forKey: .showHidden)
        try container.encode(currentScreenOnly, forKey: .currentScreenOnly)
        try container.encode(previews, forKey: .previews)
        try container.encode(switcherGroupsApps, forKey: .switcherGroupsApps)
        try container.encode(switcherNumberKeys, forKey: .switcherNumberKeys)
        try container.encode(switcherHoverPreview, forKey: .switcherHoverPreview)
        try container.encode(switcherPreviewDelay, forKey: .switcherPreviewDelay)
        try container.encode(switcherCardSize, forKey: .switcherCardSize)
        try container.encode(switcherConfirmOnRelease, forKey: .switcherConfirmOnRelease)
        try container.encode(switcherCloseAnimation, forKey: .switcherCloseAnimation)
        try container.encode(layoutGap, forKey: .layoutGap)
        try container.encode(smoothScroll, forKey: .smoothScroll)
        try container.encode(reverseScroll, forKey: .reverseScroll)
        try container.encode(scrollSpeed, forKey: .scrollSpeed)
        try container.encode(scrollDuration, forKey: .scrollDuration)
        try container.encode(excludedApps, forKey: .excludedApps)
        try container.encode(recordSystemAudio, forKey: .recordSystemAudio)
        try container.encode(recordMicrophone, forKey: .recordMicrophone)
        try container.encode(recordMicrophoneDeviceID, forKey: .recordMicrophoneDeviceID)
        try container.encode(recordFormat, forKey: .recordFormat)
        try container.encode(recordFPS, forKey: .recordFPS)
        try container.encode(recordResolution, forKey: .recordResolution)
        try container.encode(recordQuality, forKey: .recordQuality)
        try container.encode(recordCursor, forKey: .recordCursor)
        try container.encode(recordMouseClicks, forKey: .recordMouseClicks)
        try container.encode(recordCountdown, forKey: .recordCountdown)
        try container.encode(recordMaxMinutes, forKey: .recordMaxMinutes)
        try container.encode(captureFormat, forKey: .captureFormat)
        try container.encode(captureJPEGQuality, forKey: .captureJPEGQuality)
        try container.encode(captureSaveHistory, forKey: .captureSaveHistory)
        try container.encode(captureTranslationTarget, forKey: .captureTranslationTarget)
        try container.encode(shortcuts, forKey: .shortcuts)
        try container.encode(fileTemplates, forKey: .fileTemplates)
        try container.encode(snapOnDrag, forKey: .snapOnDrag)
        try container.encode(titlebarDoubleClickZoom, forKey: .titlebarDoubleClickZoom)
        try container.encode(snapRequiresOption, forKey: .snapRequiresOption)
        try container.encode(dockShowsTrash, forKey: .dockShowsTrash)
        try container.encode(dockShowsMinimized, forKey: .dockShowsMinimized)
        try container.encode(shelfCopiesFiles, forKey: .shelfCopiesFiles)
        try container.encode(launcherRecents, forKey: .launcherRecents)
        try container.encode(launcher, forKey: .launcher)
        try container.encode(hiddenApps, forKey: .hiddenApps)
        try container.encode(launcherCoversSystemUI, forKey: .launcherCoversSystemUI)
        try container.encode(autoCheckUpdates, forKey: .autoCheckUpdates)
        try container.encodeIfPresent(lastUpdateCheckAt, forKey: .lastUpdateCheckAt)
        try container.encodeIfPresent(lastAutoUpdateAttemptAt, forKey: .lastAutoUpdateAttemptAt)
        try container.encodeIfPresent(skippedUpdateVersion, forKey: .skippedUpdateVersion)
    }
}

public struct LauncherItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var appID: String?
    public var title: String?
    public var children: [LauncherItem]?
    public init(appID: String) { id = appID; self.appID = appID }
    public init(folder: String, children: [LauncherItem]) {
        id = UUID().uuidString; title = folder; self.children = children
    }
    public var isFolder: Bool { children != nil }
    public var isEmptySlot: Bool { appID == nil && children == nil }
    public static func emptySlot() -> LauncherItem {
        var item = LauncherItem(appID: ""); item.id = "empty:" + UUID().uuidString; item.appID = nil; return item
    }
}

public enum LauncherOrganizer {
    /// Move without grouping. A drop outside a folder extracts its child onto the home grid.
    public static func reorder(_ source: String, before target: String?, items: [LauncherItem], endIndex: Int = .max) -> [LauncherItem] {
        relocate(source, target: target, after: false, items: items, endIndex: endIndex)
    }
    public static func reorder(_ source: String, after target: String, items: [LauncherItem]) -> [LauncherItem] {
        relocate(source, target: target, after: true, items: items, endIndex: .max)
    }
    private static func relocate(_ source: String, target: String?, after: Bool, items: [LauncherItem], endIndex: Int) -> [LauncherItem] {
        guard source != target else { return items }
        var result = items, extracted: LauncherItem?
        if let i = result.firstIndex(where: { $0.id == source }) { extracted = result.remove(at: i) }
        else {
            for i in result.indices {
                if let j = result[i].children?.firstIndex(where: { $0.id == source }) { extracted = result[i].children?.remove(at: j); break }
            }
        }
        guard let extracted else { return items }
        if let target {
            if let i = result.firstIndex(where: { $0.id == target }) { result.insert(extracted, at: i + (after ? 1 : 0)) }
            else {
                guard !extracted.isFolder else { return items }
                var found = false
                for i in result.indices {
                    if let j = result[i].children?.firstIndex(where: { $0.id == target }) { result[i].children?.insert(extracted, at: j + (after ? 1 : 0)); found = true; break }
                }
                guard found else { return items }
            }
        } else { result.insert(extracted, at: max(0, min(endIndex, result.count))) }
        result.removeAll { $0.isFolder && $0.children?.isEmpty == true }
        return result
    }
    /// Preserve user order and folders; prune removed apps, append newly discovered apps once.
    public static func reconcile(_ items: [LauncherItem], available: [String]) -> [LauncherItem] {
        let valid = Set(available)
        var seen = Set<String>()
        func clean(_ item: LauncherItem) -> LauncherItem? {
            if item.isEmptySlot { return item }
            if let app = item.appID {
                guard valid.contains(app), seen.insert(app).inserted else { return nil }
                return item
            }
            guard let children = item.children else { return nil }
            let kept = children.compactMap(clean)
            guard !kept.isEmpty || children.isEmpty else { return nil }
            var folder = item; folder.children = kept; return folder
        }
        var result = items.compactMap(clean)
        for id in available where seen.insert(id).inserted { result.append(LauncherItem(appID: id)) }
        return result
    }
    public static func move(_ source: String, onto target: String, items: [LauncherItem], folderName: String) -> [LauncherItem] {
        guard source != target else { return items }
        var result = items
        var extracted: LauncherItem?
        if let index = result.firstIndex(where: { $0.id == source }) { extracted = result.remove(at: index) }
        else {
            for index in result.indices {
                if let child = result[index].children?.firstIndex(where: { $0.id == source }) { extracted = result[index].children?.remove(at: child); break }
            }
        }
        guard let moving = extracted else { return items }
        if let index = result.firstIndex(where: { $0.id == target }) {
            if moving.isFolder { result.insert(moving, at: index) }
            else if result[index].isFolder { result[index].children?.append(moving) }
            else { result[index] = LauncherItem(folder: folderName, children: [result[index], moving]) }
        } else {
            guard !moving.isFolder else { return items }
            var inserted = false
            for index in result.indices {
                if let child = result[index].children?.firstIndex(where: { $0.id == target }) { result[index].children?.insert(moving, at: child); inserted = true; break }
            }
            guard inserted else { return items }
        }
        result.removeAll { $0.isFolder && $0.children?.isEmpty == true }
        return result
    }
}

public enum WindowPlacement: String, CaseIterable, Identifiable, Sendable {
    case left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight
    case leftThird, middleThird, rightThird, maximize, center, restore, previousScreen, nextScreen
    public var id: String { rawValue }
    public func title(english: Bool) -> String {
        let names: [(String, String)] = [("左半屏","Left half"),("右半屏","Right half"),("上半屏","Top half"),("下半屏","Bottom half"),
            ("左上角","Top left"),("右上角","Top right"),("左下角","Bottom left"),("右下角","Bottom right"),
            ("左侧三分之一","Left third"),("中间三分之一","Middle third"),("右侧三分之一","Right third"),
            ("最大化","Maximize"),("居中","Center"),("恢复","Restore"),("上一显示器","Previous display"),("下一显示器","Next display")]
        let n = names[Self.allCases.firstIndex(of: self)!]; return english ? n.1 : n.0
    }
    /// Coordinates are AppKit screen points, including negative origins on secondary displays.
    public func rect(in screen: CGRect, current: CGRect, gap: Double) -> CGRect {
        let g = max(0, min(gap, min(screen.width, screen.height) / 10))
        var r = screen.insetBy(dx: g, dy: g)
        switch self {
        case .left: r.size.width = (r.width - g) / 2
        case .right: r.origin.x += (r.width + g) / 2; r.size.width = (r.width - g) / 2
        case .top: r.origin.y += (r.height + g) / 2; r.size.height = (r.height - g) / 2
        case .bottom: r.size.height = (r.height - g) / 2
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            let w = (r.width - g) / 2, h = (r.height - g) / 2
            if self == .topRight || self == .bottomRight { r.origin.x += w + g }
            if self == .topRight || self == .topLeft { r.origin.y += h + g }
            r.size = CGSize(width: w, height: h)
        case .leftThird, .middleThird, .rightThird:
            let w = (r.width - 2 * g) / 3
            let index = self == .leftThird ? 0.0 : self == .middleThird ? 1.0 : 2.0
            r.origin.x += index * (w + g); r.size.width = w
        case .center:
            r.size = CGSize(width: min(current.width, r.width), height: min(current.height, r.height))
            r.origin = CGPoint(x: screen.midX - r.width / 2, y: screen.midY - r.height / 2)
        default: break
        }
        return r.integral
    }
}

public enum ScreenCoordinates {
    public static func flip(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}
