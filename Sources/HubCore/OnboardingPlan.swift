import Foundation

/// System permissions or macOS extensions that Wisp modules can depend on.
public enum OnboardingPermissionKind: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case accessibility
    case screenRecording
    case finderExtension
    case microphone
    case fullDiskAccess

    public var id: String { rawValue }

    public func title(english: Bool) -> String {
        switch self {
        case .accessibility:
            return english ? "Accessibility" : "辅助功能"
        case .screenRecording:
            return english ? "Screen & System Audio Recording" : "屏幕与系统音频录制"
        case .finderExtension:
            return english ? "Finder Extension" : "访达扩展"
        case .microphone:
            return english ? "Microphone" : "麦克风"
        case .fullDiskAccess:
            return english ? "Full Disk Access" : "完全磁盘访问"
        }
    }

    public var symbol: String {
        switch self {
        case .accessibility: return "accessibility"
        case .screenRecording: return "rectangle.dashed.badge.record"
        case .finderExtension: return "puzzlepiece.extension"
        case .microphone: return "mic.fill"
        case .fullDiskAccess: return "externaldrive.badge.checkmark"
        }
    }
}

/// Necessity tier for a permission given a set of enabled modules.
public enum OnboardingPermissionPriority: Int, Codable, Equatable, Comparable, Sendable {
    case optional = 0
    case required = 1

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Real observable permission state surfaced consistently across onboarding, Settings
/// Overview, Permission Center, and feature modules. Never fabricates certainty where
/// macOS public APIs cannot distinguish user refusal from pending restart.
public enum OnboardingPermissionStatus: Equatable, Sendable {
    case checking
    case notGranted
    case granted
    case denied
    case restricted
    case needsRestart
    case probeError(String)

    public var isGranted: Bool { self == .granted }

    public var isProbeError: Bool {
        if case .probeError = self { return true }
        return false
    }

    public func label(english: Bool) -> String {
        switch self {
        case .checking: return english ? "Checking…" : "正在检测"
        case .notGranted: return english ? "Not granted" : "未授权"
        case .granted: return english ? "Granted" : "已授权"
        case .denied: return english ? "Denied" : "已拒绝"
        case .restricted: return english ? "Restricted" : "受系统限制"
        case .needsRestart: return english ? "May need restart" : "可能需要重启"
        case .probeError: return english ? "Check failed" : "检测异常"
        }
    }

    public func guidance(for kind: OnboardingPermissionKind, english: Bool) -> String? {
        switch self {
        case .denied:
            return english
                ? "Access was denied earlier. Open System Settings to allow Wisp, then return here."
                : "系统记录为已拒绝。请前往系统设置手动允许 Wisp，返回后会自动重新检测。"
        case .restricted:
            return english
                ? "Restricted by system policy, parental controls, or device management (MDM)."
                : "受系统策略、屏幕使用时间或设备管理（MDM）限制，当前账号无法授权。"
        case .needsRestart:
            return english
                ? "If already enabled in System Settings, restart Wisp so macOS refreshes this process’s grant."
                : "若已在系统设置中开启开关但状态未生效，请重启 Wisp 以重新读取进程权限。"
        case .probeError(let detail):
            return english
                ? "Could not verify status (\(detail)). Try checking again."
                : "无法确认当前状态（\(detail)），请点击重新检测。"
        case .checking, .notGranted, .granted:
            return nil
        }
    }
}

/// Fine-grained feature flags that control whether optional capabilities apply.
public struct OnboardingPermissionContext: Equatable, Sendable {
    public var launcherPinchEnabled: Bool
    public var dockShowsTrash: Bool
    public var dockPreviewOnHover: Bool

    public init(
        launcherPinchEnabled: Bool = false,
        dockShowsTrash: Bool = true,
        dockPreviewOnHover: Bool = true
    ) {
        self.launcherPinchEnabled = launcherPinchEnabled
        self.dockShowsTrash = dockShowsTrash
        self.dockPreviewOnHover = dockPreviewOnHover
    }

    public init(preferences: HubPreferences) {
        self.launcherPinchEnabled = preferences.launcher.pinch != "off"
        self.dockShowsTrash = preferences.dockShowsTrash
        self.dockPreviewOnHover = preferences.dockPreviewOnHover
    }
}

/// A single deduplicated permission requirement with its highest priority and exact module roles.
public struct OnboardingPermissionItem: Identifiable, Equatable, Sendable {
    public let kind: OnboardingPermissionKind
    public let priority: OnboardingPermissionPriority
    public let requiredModules: [HubModule]
    public let optionalModules: [HubModule]

    public var id: OnboardingPermissionKind { kind }
    public var allModules: [HubModule] { requiredModules + optionalModules }

    public init(
        kind: OnboardingPermissionKind,
        priority: OnboardingPermissionPriority,
        requiredModules: [HubModule],
        optionalModules: [HubModule]
    ) {
        self.kind = kind
        self.priority = priority
        self.requiredModules = requiredModules
        self.optionalModules = optionalModules
    }

    /// Explains why this permission is requested for the currently selected modules.
    public func purposeSummary(english: Bool) -> String {
        let reqNames = requiredModules.map { $0.title(english: english) }.joined(separator: english ? ", " : "、")
        let optNames = optionalModules.map { $0.title(english: english) }.joined(separator: english ? ", " : "、")
        switch kind {
        case .accessibility:
            if !requiredModules.isEmpty && !optionalModules.isEmpty {
                return english
                    ? "Required by \(reqNames) for window and mouse control; optionally enhances \(optNames)."
                    : "「\(reqNames)」必需，用于控制窗口与鼠标滚动；同时可增强「\(optNames)」。"
            } else if !requiredModules.isEmpty {
                return english
                    ? "Required by \(reqNames) to read/focus windows, snap edges, or process mouse scrolling."
                    : "「\(reqNames)」必需，用于读取与排列窗口、边缘吸附或平滑鼠标滚动。"
            } else {
                return english
                    ? "Optional enhancement for \(optNames) (window actions, auto-scroll capture, or pinch gesture)."
                    : "「\(optNames)」可选增强，用于应用栏窗口操作、长截图自动滚动或捏合手势。"
            }
        case .screenRecording:
            if !requiredModules.isEmpty && !optionalModules.isEmpty {
                return english
                    ? "Required by \(reqNames) to capture screen pixels; optionally provides live window thumbnails for \(optNames)."
                    : "「\(reqNames)」必需，用于捕获屏幕画面；同时为「\(optNames)」提供窗口缩略图预览（可选）。"
            } else if !requiredModules.isEmpty {
                return english
                    ? "Required by \(reqNames) to freeze, annotate, recognize text, or record screen and system audio."
                    : "「\(reqNames)」必需，用于截屏、标注、识字翻译或录制屏幕与系统声音。"
            } else {
                return english
                    ? "Optional enhancement for \(optNames) to display live window thumbnail previews."
                    : "「\(optNames)」可选增强，用于在切换或悬停时显示窗口缩略图预览。"
            }
        case .finderExtension:
            return english
                ? "Enables the Wisp context menu in Finder and on the desktop (System Settings → Extensions → Added Extensions)."
                : "在系统设置「扩展」中启用访达与桌面右键的「Wisp」文件菜单。"
        case .microphone:
            return english
                ? "Optional for \(optNames): records voice narration alongside screen video."
                : "「\(optNames)」可选增强：录屏时同步录制麦克风旁白。"
        case .fullDiskAccess:
            return english
                ? "Optional & not recommended by default: only used by \(optNames) to detect whether the Trash is empty."
                : "可选增强（可忽略，默认不推荐授予）：仅用于「\(optNames)」识别废纸篓是否为空。"
        }
    }

    /// Explains the exact degraded behavior if the user declines or skips this permission.
    public func declineImpact(english: Bool) -> String {
        switch kind {
        case .accessibility:
            if !requiredModules.isEmpty {
                return english
                    ? "If skipped: window switching, tiling/snapping, and mouse scrolling cannot control other apps; other enabled modules continue to work."
                    : "暂不开启时：窗口切换、分屏吸附与鼠标滚动无法控制其他应用；其余已选功能仍可正常使用。"
            } else {
                return english
                    ? "If skipped: core app launching and standard screenshots still work; only window control, auto-scroll capture, or pinch gestures are unavailable."
                    : "暂不开启时：基础启动与普通截图不受影响，仅应用栏窗口操作、长截图自动滚动或捏合手势暂不可用。"
            }
        case .screenRecording:
            if !requiredModules.isEmpty {
                return english
                    ? "If skipped: screenshots and screen recording cannot capture screen content until granted; window switching still lists titles without thumbnails."
                    : "暂不开启时：截图与录屏暂无法获取画面；窗口切换仍可按标题切换，仅不显示缩略图。"
            } else {
                return english
                    ? "If skipped: basic window switching and Dock app launching work normally without live thumbnails."
                    : "暂不开启时：基础窗口切换与应用栏启动正常使用，仅不显示实时缩略图。"
            }
        case .finderExtension:
            return english
                ? "If skipped: Finder right-click entries will not appear, while in-app archive and file tools remain available."
                : "暂不开启时：访达与桌面右键不会出现 Wisp 菜单，应用内归档与文件工具仍可使用。"
        case .microphone:
            return english
                ? "If skipped: screen recording still works normally without microphone narration."
                : "暂不开启时：屏幕录制照常可用，仅不录制麦克风旁白。"
        case .fullDiskAccess:
            return english
                ? "If ignored: Trash shows a neutral badge and dragging files to Trash still works normally."
                : "忽略不影响正常使用：仍可拖放文件到废纸篓，仅废纸篓图标不区分空/满状态。"
        }
    }
}

/// Complete deduplicated permission plan produced for a module selection.
public struct OnboardingPermissionPlan: Equatable, Sendable {
    public let required: [OnboardingPermissionItem]
    public let optional: [OnboardingPermissionItem]

    public var all: [OnboardingPermissionItem] { required + optional }
    public var isEmpty: Bool { required.isEmpty && optional.isEmpty }
    public var hasRequired: Bool { !required.isEmpty }

    public init(required: [OnboardingPermissionItem], optional: [OnboardingPermissionItem]) {
        self.required = required
        self.optional = optional
    }
}

/// Single source of truth for mapping selected Wisp modules to required & optional macOS permissions.
/// Shared by the onboarding wizard, settings Overview permission badge, and Permission Center.
public enum OnboardingPermissionPlanner {
    /// Default recommended modules for a fresh install (7 on; Dock and Mouse off).
    public static let recommendedModules: Set<HubModule> = [
        .launcher, .switcher, .layout, .capture, .recorder, .files, .shelf
    ]

    /// Canonical order used when listing permissions in UI.
    private static let canonicalOrder: [OnboardingPermissionKind] = [
        .accessibility, .screenRecording, .finderExtension, .microphone, .fullDiskAccess
    ]

    public static func plan(
        for enabled: Set<HubModule>,
        context: OnboardingPermissionContext = OnboardingPermissionContext()
    ) -> OnboardingPermissionPlan {
        var requiredMap: [OnboardingPermissionKind: [HubModule]] = [:]
        var optionalMap: [OnboardingPermissionKind: [HubModule]] = [:]

        func addRequired(_ kind: OnboardingPermissionKind, for module: HubModule) {
            requiredMap[kind, default: []].append(module)
        }
        func addOptional(_ kind: OnboardingPermissionKind, for module: HubModule) {
            optionalMap[kind, default: []].append(module)
        }

        for module in HubModule.allCases where enabled.contains(module) {
            switch module {
            case .switcher:
                addRequired(.accessibility, for: .switcher)
                addOptional(.screenRecording, for: .switcher)
            case .layout:
                addRequired(.accessibility, for: .layout)
            case .mouse:
                addRequired(.accessibility, for: .mouse)
            case .capture:
                addRequired(.screenRecording, for: .capture)
                addOptional(.accessibility, for: .capture)
            case .recorder:
                addRequired(.screenRecording, for: .recorder)
                addOptional(.microphone, for: .recorder)
            case .files:
                addRequired(.finderExtension, for: .files)
            case .dock:
                addOptional(.accessibility, for: .dock)
                if context.dockPreviewOnHover {
                    addOptional(.screenRecording, for: .dock)
                }
                if context.dockShowsTrash {
                    addOptional(.fullDiskAccess, for: .dock)
                }
            case .launcher:
                if context.launcherPinchEnabled {
                    addOptional(.accessibility, for: .launcher)
                }
            case .shelf:
                break
            }
        }

        var requiredItems: [OnboardingPermissionItem] = []
        var optionalItems: [OnboardingPermissionItem] = []

        for kind in canonicalOrder {
            let req = requiredMap[kind] ?? []
            let opt = optionalMap[kind] ?? []
            guard !req.isEmpty || !opt.isEmpty else { continue }
            if !req.isEmpty {
                requiredItems.append(OnboardingPermissionItem(
                    kind: kind,
                    priority: .required,
                    requiredModules: req,
                    optionalModules: opt
                ))
            } else {
                optionalItems.append(OnboardingPermissionItem(
                    kind: kind,
                    priority: .optional,
                    requiredModules: [],
                    optionalModules: opt
                ))
            }
        }
        return OnboardingPermissionPlan(required: requiredItems, optional: optionalItems)
    }

    public static func plan(for preferences: HubPreferences) -> OnboardingPermissionPlan {
        plan(for: preferences.enabled, context: OnboardingPermissionContext(preferences: preferences))
    }

    /// Exact deduplicated permission kinds relevant to `enabled` modules under `context`.
    /// Drives on-demand probing so disabled or permission-free modules trigger zero probes.
    public static func relevantPermissionKinds(
        for enabled: Set<HubModule>,
        context: OnboardingPermissionContext = OnboardingPermissionContext()
    ) -> Set<OnboardingPermissionKind> {
        Set(plan(for: enabled, context: context).all.map(\.kind))
    }

    public static func relevantPermissionKinds(for preferences: HubPreferences) -> Set<OnboardingPermissionKind> {
        relevantPermissionKinds(for: preferences.enabled, context: OnboardingPermissionContext(preferences: preferences))
    }

    /// Returns the required permissions for `preferences` that are not currently granted.
    /// Used by Settings Overview so users who only enabled permission-free modules (e.g. Shelf
    /// or Launchpad) never see irrelevant permission warnings.
    public static func missingRequiredPermissions(
        for preferences: HubPreferences,
        granted: (OnboardingPermissionKind) -> Bool
    ) -> [OnboardingPermissionItem] {
        plan(for: preferences).required.filter { !granted($0.kind) }
    }
}
